-- =====================================================================
-- 02_triggers_procedures.sql   (run after 01)
-- Stored procedures are written as FUNCTIONS (prefix sp_) because
-- Supabase's supabase.rpc() can only call functions.
-- =====================================================================

-- Clean up any older v1 function signatures so PostgreSQL has no ambiguous overloads
DROP FUNCTION IF EXISTS sp_login(VARCHAR, TEXT);
DROP FUNCTION IF EXISTS sp_validate_session(TEXT);
DROP FUNCTION IF EXISTS sp_logout(TEXT);
DROP FUNCTION IF EXISTS fn_require_admin(TEXT);
DROP FUNCTION IF EXISTS sp_list_staff(TEXT);
DROP FUNCTION IF EXISTS sp_add_staff(TEXT, VARCHAR, VARCHAR, VARCHAR, VARCHAR, TEXT);
DROP FUNCTION IF EXISTS sp_delete_staff(TEXT, INT);
DROP FUNCTION IF EXISTS sp_cancel_appointment(INT);
DROP FUNCTION IF EXISTS sp_record_visit(INT, VARCHAR, TEXT, TEXT, TEXT, DATE);
DROP FUNCTION IF EXISTS sp_collect_payment(INT, INT, VARCHAR);
DROP FUNCTION IF EXISTS sp_reverse_payment(INT, INT);


-- =====================================================================
-- TRIGGERS
-- =====================================================================

-- T0: only dummy patients can be deleted; remove their reservations, but
--     preserve any patient with non-dummy, payment, or visit history.
CREATE OR REPLACE FUNCTION trg_fn_patient_protect_real() RETURNS TRIGGER AS $$
BEGIN
    IF NOT OLD.is_dummy THEN
        RAISE EXCEPTION 'Real patients cannot be deleted (only dummy patients can be deleted)';
    END IF;

    IF EXISTS (
        SELECT 1
        FROM appointment a
        LEFT JOIN payment p ON p.appt_id = a.appointment_id
        LEFT JOIN visit v ON v.appt_id = a.appointment_id
        WHERE a.mr_no = OLD.mr_no
          AND (NOT a.is_dummy_slot OR p.payment_id IS NOT NULL OR v.visit_id IS NOT NULL)
    ) THEN
        RAISE EXCEPTION 'Dummy patient cannot be deleted because it has a non-dummy appointment, payment, or visit history';
    END IF;

    DELETE FROM appointment WHERE mr_no = OLD.mr_no;
    RETURN OLD;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_patient_protect_real BEFORE DELETE ON patient
FOR EACH ROW EXECUTE FUNCTION trg_fn_patient_protect_real();

-- T1: only an active doctor can get a schedule
--     (checked on insert / doctor change, so a session of an inactive doctor can still be cancelled)
CREATE OR REPLACE FUNCTION trg_fn_schedule_doctor_active() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.doc_id = OLD.doc_id THEN RETURN NEW; END IF;
    IF (SELECT status FROM doctor WHERE doc_id = NEW.doc_id) <> 'active' THEN
        RAISE EXCEPTION 'Doctor is inactive, cannot add a schedule';
    END IF;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_schedule_doctor_active BEFORE INSERT OR UPDATE ON schedule
FOR EACH ROW EXECUTE FUNCTION trg_fn_schedule_doctor_active();


-- HELPER: find an unused, still-valid follow-up for this patient with this session's doctor.
--   Valid when: an earlier visit of the SAME patient with the SAME doctor has follow_up_by set,
--   the session date is on or before follow_up_by, and that follow-up was not used already
--   (by another appointment that is not cancelled). Returns the visit_id or NULL.
CREATE OR REPLACE FUNCTION fn_find_followup(p_mr_no INT, p_schedule_id INT, p_ignore_appt INT DEFAULT NULL)
RETURNS INT AS $$
    SELECT v.visit_id
    FROM visit v
    JOIN appointment a  ON a.appointment_id = v.appt_id
    JOIN schedule s0    ON s0.schedule_id   = a.schedule_id     -- session of the old visit
    JOIN schedule s     ON s.schedule_id    = p_schedule_id     -- session being booked
    WHERE a.mr_no = p_mr_no
      AND s0.doc_id = s.doc_id
      AND v.follow_up_by IS NOT NULL
      AND s.session_date >  v.visit_date
      AND s.session_date <= v.follow_up_by
      AND NOT EXISTS (SELECT 1 FROM appointment x
                      WHERE x.followup_of_visit_id = v.visit_id AND x.status <> 'cancelled'
                        AND x.appointment_id IS DISTINCT FROM p_ignore_appt)
    ORDER BY v.visit_date DESC
    LIMIT 1;
$$ LANGUAGE sql STABLE;


-- T2: booking rules
--   - dummy patient -> slot is marked as a DUMMY (reserved for emergency)
--   - no past sessions; a real patient cannot be booked twice in one session
--   - capacity: regular + dummy bookings count towards max_patient
--   - session full -> needs an override reason (extra patient). Dummy can't overflow.
--   - slot_no is given automatically
--   - FREE FOLLOW-UP: if the patient has a valid follow-up with this doctor,
--     followup_of_visit_id is filled automatically (payment will be Rs 0)
CREATE OR REPLACE FUNCTION trg_fn_appointment_rules() RETURNS TRIGGER AS $$
DECLARE v_booked INT; v_max INT; v_date DATE; v_dummy BOOLEAN; v_sstatus VARCHAR;
BEGIN
    SELECT max_patient, session_date, status INTO v_max, v_date, v_sstatus FROM schedule WHERE schedule_id = NEW.schedule_id;

    IF v_sstatus = 'cancelled' THEN
        RAISE EXCEPTION 'This session was cancelled by the doctor. Choose another date.';
    END IF;
    SELECT is_dummy INTO v_dummy FROM patient WHERE mr_no = NEW.mr_no;
    NEW.is_dummy_slot := COALESCE(v_dummy, FALSE);

    IF v_date < CURRENT_DATE THEN
        RAISE EXCEPTION 'Cannot book a session in the past';
    END IF;

    IF NOT NEW.is_dummy_slot AND EXISTS (SELECT 1 FROM appointment WHERE schedule_id = NEW.schedule_id
               AND mr_no = NEW.mr_no AND status <> 'cancelled') THEN
        RAISE EXCEPTION 'This patient is already booked in this session';
    END IF;

    SELECT COUNT(*) INTO v_booked FROM appointment
    WHERE schedule_id = NEW.schedule_id AND status NOT IN ('cancelled','on_hold') AND override_reason IS NULL;

    IF v_booked >= v_max THEN
        IF NEW.is_dummy_slot THEN
            RAISE EXCEPTION 'Session is full, no slot left to reserve as dummy';
        END IF;
        IF COALESCE(trim(NEW.override_reason), '') = '' THEN
            RAISE EXCEPTION 'Session is full (% of %). Use a DUMMY slot or enter an override reason to add an extra patient.', v_booked, v_max;
        END IF;
    ELSE
        NEW.override_reason := NULL;     -- not needed when there is space
    END IF;

    -- free follow-up link (never for a dummy)
    NEW.followup_of_visit_id := CASE WHEN NEW.is_dummy_slot THEN NULL
                                     ELSE fn_find_followup(NEW.mr_no, NEW.schedule_id) END;

    SELECT COALESCE(MAX(slot_no), 0) + 1 INTO NEW.slot_no FROM appointment WHERE schedule_id = NEW.schedule_id;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_appointment_rules BEFORE INSERT ON appointment
FOR EACH ROW EXECUTE FUNCTION trg_fn_appointment_rules();


-- T3: payment amount = doctor's consultation fee (0 for 'free');
--     FREE FOLLOW-UP appointment -> amount 0 and payer_type 'followup' (always);
--     payment only allowed for a 'booked' appointment
CREATE OR REPLACE FUNCTION trg_fn_payment_before_insert() RETURNS TRIGGER AS $$
DECLARE v_status VARCHAR; v_dummy BOOLEAN; v_followup INT;
BEGIN
    SELECT a.status, a.is_dummy_slot, a.followup_of_visit_id, d.consultation_fee
    INTO v_status, v_dummy, v_followup, NEW.amount
    FROM appointment a JOIN schedule s ON s.schedule_id = a.schedule_id
                       JOIN doctor d   ON d.doc_id = s.doc_id
    WHERE a.appointment_id = NEW.appt_id;

    IF v_status IS DISTINCT FROM 'booked' THEN
        RAISE EXCEPTION 'Payment can only be confirmed for a booked (unpaid) appointment';
    END IF;
    IF v_dummy THEN
        RAISE EXCEPTION 'This is a DUMMY slot. Assign a real patient first.';
    END IF;
    IF v_followup IS NOT NULL THEN
        NEW.amount := 0;
        NEW.payer_type := 'followup';
    ELSIF NEW.payer_type = 'followup' THEN
        RAISE EXCEPTION 'This appointment is not a free follow-up';
    ELSIF NEW.payer_type = 'free' THEN
        NEW.amount := 0;
    END IF;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_payment_before_insert BEFORE INSERT ON payment
FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_before_insert();


-- T4: after payment, appointment becomes 'confirmed' (now visible to the doctor as ready)
CREATE OR REPLACE FUNCTION trg_fn_payment_confirms_appt() RETURNS TRIGGER AS $$
BEGIN
    UPDATE appointment SET status = 'confirmed' WHERE appointment_id = NEW.appt_id;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_payment_confirms_appt AFTER INSERT ON payment
FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_confirms_appt();


-- T5: payment guard - amount/appointment never edited, no double reversal, time stamped
CREATE OR REPLACE FUNCTION trg_fn_payment_guard() RETURNS TRIGGER AS $$
BEGIN
    IF NEW.amount <> OLD.amount OR NEW.appt_id <> OLD.appt_id THEN
        RAISE EXCEPTION 'Amount or appointment of a payment cannot be changed';
    END IF;
    IF OLD.status = 'reversed' THEN
        RAISE EXCEPTION 'Payment is already reversed';
    END IF;
    IF NEW.status = 'reversed' THEN
        IF NEW.reversed_by IS NULL THEN RAISE EXCEPTION 'reversed_by is required'; END IF;
        NEW.reversed_at := CURRENT_TIMESTAMP;
    END IF;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_payment_guard BEFORE UPDATE ON payment
FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_guard();


-- T6: a visit only for a confirmed (paid) appointment, and never for a future session date
CREATE OR REPLACE FUNCTION trg_fn_visit_check() RETURNS TRIGGER AS $$
DECLARE v_status VARCHAR; v_date DATE;
BEGIN
    SELECT a.status, s.session_date INTO v_status, v_date
    FROM appointment a JOIN schedule s ON s.schedule_id = a.schedule_id
    WHERE a.appointment_id = NEW.appt_id;

    IF v_status IS DISTINCT FROM 'confirmed' THEN
        RAISE EXCEPTION 'Visit allowed only after payment is confirmed';
    END IF;
    IF v_date > CURRENT_DATE THEN
        RAISE EXCEPTION 'Cannot record a visit for a future appointment (%)', v_date;
    END IF;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_visit_check BEFORE INSERT ON visit
FOR EACH ROW EXECUTE FUNCTION trg_fn_visit_check();


-- T7: after a visit, appointment becomes 'completed'
CREATE OR REPLACE FUNCTION trg_fn_visit_complete_appt() RETURNS TRIGGER AS $$
BEGIN
    UPDATE appointment SET status = 'completed' WHERE appointment_id = NEW.appt_id;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_visit_complete_appt AFTER INSERT ON visit
FOR EACH ROW EXECUTE FUNCTION trg_fn_visit_complete_appt();


-- T8: visit edit log - appointment/date can't change; stamps who/when; counts edits;
--     records old vs new values into visit_edit_history for legal auditability
CREATE OR REPLACE FUNCTION trg_fn_visit_edit_log() RETURNS TRIGGER AS $$
BEGIN
    IF NEW.appt_id <> OLD.appt_id OR NEW.visit_date <> OLD.visit_date THEN
        RAISE EXCEPTION 'Appointment and visit date of a visit cannot be changed';
    END IF;
    IF NEW.updated_by IS NULL THEN
        RAISE EXCEPTION 'updated_by (doctor) is required to edit a visit';
    END IF;

    NEW.updated_at := CURRENT_TIMESTAMP;
    NEW.edit_count := OLD.edit_count + 1;

    INSERT INTO visit_edit_history (
        visit_id, edited_by, edited_at,
        old_visit_type, new_visit_type,
        old_diagnosis, new_diagnosis,
        old_prescription, new_prescription,
        old_report_notes, new_report_notes,
        old_follow_up_by, new_follow_up_by
    ) VALUES (
        OLD.visit_id, NEW.updated_by, NEW.updated_at,
        OLD.visit_type, NEW.visit_type,
        OLD.diagnosis, NEW.diagnosis,
        OLD.prescription_text, NEW.prescription_text,
        OLD.report_notes, NEW.report_notes,
        OLD.follow_up_by, NEW.follow_up_by
    );

    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_visit_edit_log BEFORE UPDATE ON visit
FOR EACH ROW EXECUTE FUNCTION trg_fn_visit_edit_log();


-- T9: single-admin & account normalization guard
--   - normalizes role and username to lowercase trimmed values
--   - enforces at most ONE admin in the system
--   - prevents deleting, deactivating, or downgrading the single admin account
CREATE OR REPLACE FUNCTION trg_fn_staff_single_admin_guard() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF LOWER(OLD.role) = 'admin' THEN
            RAISE EXCEPTION 'The single admin account cannot be deleted';
        END IF;
        RETURN OLD;
    END IF;

    NEW.role := LOWER(TRIM(NEW.role));
    NEW.username := LOWER(TRIM(NEW.username));

    IF NEW.username = '' THEN
        RAISE EXCEPTION 'Username is required';
    END IF;

    IF TG_OP = 'INSERT' THEN
        IF NEW.role = 'admin' AND EXISTS (SELECT 1 FROM staff WHERE LOWER(role) = 'admin') THEN
            RAISE EXCEPTION 'Only one admin is allowed in the system';
        END IF;
    ELSIF TG_OP = 'UPDATE' THEN
        IF LOWER(OLD.role) = 'admin' AND NEW.role <> 'admin' THEN
            RAISE EXCEPTION 'The single admin role cannot be removed or downgraded';
        END IF;
        IF LOWER(OLD.role) = 'admin' AND NEW.status <> 'active' THEN
            RAISE EXCEPTION 'The single admin account cannot be deactivated';
        END IF;
        IF NEW.role = 'admin' AND LOWER(OLD.role) <> 'admin'
           AND EXISTS (SELECT 1 FROM staff WHERE LOWER(role) = 'admin' AND staff_id <> OLD.staff_id) THEN
            RAISE EXCEPTION 'Only one admin is allowed in the system';
        END IF;
    END IF;

    RETURN NEW;
END; $$ LANGUAGE plpgsql;

CREATE TRIGGER trg_staff_single_admin_guard BEFORE INSERT OR UPDATE OR DELETE ON staff
FOR EACH ROW EXECUTE FUNCTION trg_fn_staff_single_admin_guard();


-- =====================================================================
-- STORED PROCEDURES
-- SECURITY DEFINER = runs with the owner's rights, so it can read
-- password_hash even though the website (anon) cannot.
-- =====================================================================

-- helper: is this staff member an active admin?
CREATE OR REPLACE FUNCTION fn_is_admin(p_staff_id INT) RETURNS BOOLEAN AS $$
    SELECT EXISTS (SELECT 1 FROM staff WHERE staff_id = p_staff_id AND role = 'admin' AND status = 'active');
$$ LANGUAGE sql STABLE;


-- SP1: login for staff (receptionist/admin) and doctors
CREATE OR REPLACE FUNCTION sp_login(p_username VARCHAR, p_password VARCHAR)
RETURNS TABLE (user_id INT, full_name VARCHAR, role VARCHAR)
SECURITY DEFINER SET search_path = public, extensions AS $$
BEGIN
    RETURN QUERY
    SELECT s.staff_id, s.full_name, s.role FROM staff s
    WHERE LOWER(s.username) = LOWER(TRIM(p_username)) AND s.status = 'active'
      AND s.password_hash = crypt(p_password, s.password_hash)
    UNION ALL
    SELECT d.doc_id, d.full_name, 'doctor'::VARCHAR FROM doctor d
    WHERE LOWER(d.username) = LOWER(TRIM(p_username)) AND d.status = 'active'
      AND d.password_hash = crypt(p_password, d.password_hash);
    IF NOT FOUND THEN RAISE EXCEPTION 'Wrong username or password'; END IF;
END; $$ LANGUAGE plpgsql;


-- SP2: admin creates a non-admin staff account (receptionist)
CREATE OR REPLACE FUNCTION sp_create_staff(p_admin_id INT, p_name VARCHAR, p_role VARCHAR,
    p_shift VARCHAR, p_username VARCHAR, p_password VARCHAR)
RETURNS INT SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_id INT; v_user VARCHAR := LOWER(TRIM(p_username)); v_role VARCHAR := LOWER(TRIM(p_role));
BEGIN
    IF NOT fn_is_admin(p_admin_id) THEN RAISE EXCEPTION 'Only admin can create accounts'; END IF;
    IF v_role = 'admin' THEN RAISE EXCEPTION 'Only one admin is allowed in the system'; END IF;
    IF length(p_password) < 6 THEN RAISE EXCEPTION 'Password must be at least 6 characters'; END IF;
    IF EXISTS (SELECT 1 FROM doctor WHERE LOWER(username) = v_user)
       OR EXISTS (SELECT 1 FROM staff WHERE LOWER(username) = v_user) THEN
        RAISE EXCEPTION 'Username already taken';
    END IF;
    INSERT INTO staff (full_name, role, shift, username, password_hash)
    VALUES (trim(p_name), v_role, p_shift, v_user, crypt(p_password, gen_salt('bf')))
    RETURNING staff_id INTO v_id;
    RETURN v_id;
END; $$ LANGUAGE plpgsql;


-- SP3: admin creates a doctor account
CREATE OR REPLACE FUNCTION sp_create_doctor(p_admin_id INT, p_name VARCHAR, p_qual VARCHAR,
    p_exp INT, p_fee NUMERIC, p_dept_id INT, p_username VARCHAR, p_password VARCHAR)
RETURNS INT SECURITY DEFINER SET search_path = public, extensions AS $$
DECLARE v_id INT; v_user VARCHAR := LOWER(TRIM(p_username));
BEGIN
    IF NOT fn_is_admin(p_admin_id) THEN RAISE EXCEPTION 'Only admin can create accounts'; END IF;
    IF length(p_password) < 6 THEN RAISE EXCEPTION 'Password must be at least 6 characters'; END IF;
    IF EXISTS (SELECT 1 FROM staff WHERE LOWER(username) = v_user)
       OR EXISTS (SELECT 1 FROM doctor WHERE LOWER(username) = v_user) THEN
        RAISE EXCEPTION 'Username already taken';
    END IF;
    INSERT INTO doctor (full_name, qualification, exp_years, consultation_fee, dept_id, username, password_hash)
    VALUES (trim(p_name), p_qual, p_exp, p_fee, p_dept_id, v_user, crypt(p_password, gen_salt('bf')))
    RETURNING doc_id INTO v_id;
    RETURN v_id;
END; $$ LANGUAGE plpgsql;


-- SP4: receptionist books an appointment (T2 checks the rules)
CREATE OR REPLACE FUNCTION sp_book_appointment(p_schedule_id INT, p_mr_no INT, p_staff_id INT,
    p_booking_type VARCHAR DEFAULT 'walk-in', p_override_reason TEXT DEFAULT NULL)
RETURNS INT AS $$
DECLARE v_id INT;
BEGIN
    INSERT INTO appointment (schedule_id, mr_no, staff_id, slot_no, booking_type, override_reason)
    VALUES (p_schedule_id, p_mr_no, p_staff_id, 1, p_booking_type, NULLIF(trim(p_override_reason), ''))
    RETURNING appointment_id INTO v_id;     -- slot_no is replaced by T2
    RETURN v_id;
END; $$ LANGUAGE plpgsql;


-- SP5: receptionist confirms payment after the patient pays the printed receipt
--      (T3 sets amount, T4 marks appointment confirmed)
CREATE OR REPLACE FUNCTION sp_confirm_payment(p_appt_id INT, p_staff_id INT, p_payer_type VARCHAR DEFAULT 'self')
RETURNS INT AS $$
DECLARE v_id INT;
BEGIN
    INSERT INTO payment (appt_id, staff_id, amount, payer_type)
    VALUES (p_appt_id, p_staff_id, 0, p_payer_type)
    RETURNING payment_id INTO v_id;
    RETURN v_id;
END; $$ LANGUAGE plpgsql;


-- SP6: cancel an appointment. If it was already paid, the payment is reversed (refund).
CREATE OR REPLACE FUNCTION sp_cancel_appointment(p_appt_id INT, p_staff_id INT)
RETURNS VOID AS $$
DECLARE v_status VARCHAR;
BEGIN
    SELECT status INTO v_status FROM appointment WHERE appointment_id = p_appt_id;
    IF v_status NOT IN ('booked','confirmed','on_hold') THEN
        RAISE EXCEPTION 'Only booked, confirmed or on-hold appointments can be cancelled (current: %)', v_status;
    END IF;

    UPDATE payment SET status = 'reversed', reversed_by = p_staff_id
    WHERE appt_id = p_appt_id AND status = 'paid';          -- refund if paid (T5 checks)

    UPDATE appointment SET status = 'cancelled' WHERE appointment_id = p_appt_id;
END; $$ LANGUAGE plpgsql;


-- SP7: doctor records a visit - only for HIS OWN appointment (T6, T7 run after)
CREATE OR REPLACE FUNCTION sp_record_visit(p_doc_id INT, p_appt_id INT, p_visit_type VARCHAR,
    p_diagnosis TEXT, p_prescription TEXT, p_notes TEXT, p_follow_up DATE)
RETURNS INT AS $$
DECLARE v_id INT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM appointment a JOIN schedule s ON s.schedule_id = a.schedule_id
                   WHERE a.appointment_id = p_appt_id AND s.doc_id = p_doc_id) THEN
        RAISE EXCEPTION 'This appointment does not belong to you';
    END IF;
    INSERT INTO visit (appt_id, visit_type, diagnosis, prescription_text, report_notes, follow_up_by)
    VALUES (p_appt_id, p_visit_type, p_diagnosis, p_prescription, p_notes, p_follow_up)
    RETURNING visit_id INTO v_id;
    RETURN v_id;
END; $$ LANGUAGE plpgsql;


-- SP8: admin activates / deactivates a doctor or staff account
CREATE OR REPLACE FUNCTION sp_set_account_status(p_admin_id INT, p_type VARCHAR, p_id INT, p_status VARCHAR)
RETURNS VOID AS $$
BEGIN
    IF NOT fn_is_admin(p_admin_id) THEN RAISE EXCEPTION 'Only admin can change accounts'; END IF;
    IF p_type = 'doctor' THEN
        UPDATE doctor SET status = p_status WHERE doc_id = p_id;
    ELSIF p_type = 'staff' THEN
        IF p_id = p_admin_id THEN RAISE EXCEPTION 'You cannot deactivate yourself'; END IF;
        UPDATE staff SET status = p_status WHERE staff_id = p_id;
    END IF;
END; $$ LANGUAGE plpgsql;


-- SP9: put a real (emergency) patient into a DUMMY reserved slot
CREATE OR REPLACE FUNCTION sp_assign_dummy_slot(p_appt_id INT, p_mr_no INT, p_staff_id INT)
RETURNS VOID AS $$
DECLARE v_sched INT;
BEGIN
    SELECT schedule_id INTO v_sched FROM appointment
    WHERE appointment_id = p_appt_id AND is_dummy_slot AND status = 'booked';
    IF v_sched IS NULL THEN
        RAISE EXCEPTION 'Appointment % is not an open DUMMY slot', p_appt_id;
    END IF;
    IF (SELECT is_dummy FROM patient WHERE mr_no = p_mr_no) THEN
        RAISE EXCEPTION 'Choose a real patient, not a dummy one';
    END IF;
    IF EXISTS (SELECT 1 FROM appointment WHERE schedule_id = v_sched AND mr_no = p_mr_no AND status <> 'cancelled') THEN
        RAISE EXCEPTION 'This patient is already booked in this session';
    END IF;
    UPDATE appointment
    SET mr_no = p_mr_no, is_dummy_slot = FALSE, booking_type = 'emergency', staff_id = p_staff_id,
        followup_of_visit_id = fn_find_followup(p_mr_no, v_sched, p_appt_id)   -- free if valid follow-up
    WHERE appointment_id = p_appt_id;
END; $$ LANGUAGE plpgsql;


-- SP10: doctor edits his own visit (T8 logs who/when)
CREATE OR REPLACE FUNCTION sp_update_visit(p_doc_id INT, p_visit_id INT, p_visit_type VARCHAR,
    p_diagnosis TEXT, p_prescription TEXT, p_notes TEXT, p_follow_up DATE)
RETURNS VOID AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM visit v JOIN appointment a ON a.appointment_id = v.appt_id
                   JOIN schedule s ON s.schedule_id = a.schedule_id
                   WHERE v.visit_id = p_visit_id AND s.doc_id = p_doc_id) THEN
        RAISE EXCEPTION 'You can only edit your own visits';
    END IF;
    UPDATE visit SET visit_type = p_visit_type, diagnosis = p_diagnosis, prescription_text = p_prescription,
                     report_notes = p_notes, follow_up_by = p_follow_up, updated_by = p_doc_id
    WHERE visit_id = p_visit_id;
END; $$ LANGUAGE plpgsql;


-- =====================================================================
-- SCHEDULE MANAGEMENT (v5)
-- =====================================================================

-- SP11: admin generates a doctor's sessions for a date range from a weekly pattern
--       p_days = ISO weekdays, e.g. ARRAY[1,3,5] = Mon, Wed, Fri
--       Skips past dates and sessions that already exist. Returns how many were created.
CREATE OR REPLACE FUNCTION sp_generate_schedule(p_admin_id INT, p_doc_id INT, p_days INT[],
    p_shift VARCHAR, p_start TIME, p_end TIME, p_max INT, p_from DATE, p_to DATE)
RETURNS INT AS $$
DECLARE v_day DATE; v_count INT := 0;
BEGIN
    IF NOT fn_is_admin(p_admin_id) THEN RAISE EXCEPTION 'Only admin can generate schedules'; END IF;
    IF p_days IS NULL OR array_length(p_days, 1) IS NULL THEN RAISE EXCEPTION 'Choose at least one day'; END IF;
    IF p_to < p_from THEN RAISE EXCEPTION 'End date must be after start date'; END IF;
    IF p_to - p_from > 92 THEN RAISE EXCEPTION 'Generate at most 3 months at a time'; END IF;

    FOR v_day IN SELECT generate_series(GREATEST(p_from, CURRENT_DATE), p_to, INTERVAL '1 day')::DATE
    LOOP
        IF EXTRACT(ISODOW FROM v_day)::INT = ANY (p_days) THEN
            INSERT INTO schedule (doc_id, session_date, shift, start_time, end_time, max_patient)
            VALUES (p_doc_id, v_day, p_shift, p_start, p_end, p_max)
            ON CONFLICT (doc_id, session_date, shift) DO NOTHING;      -- already exists -> skip
            IF FOUND THEN v_count := v_count + 1; END IF;
        END IF;
    END LOOP;
    RETURN v_count;
END; $$ LANGUAGE plpgsql;


-- HELPER: is there a free (non-extra) slot in this session for this patient?
CREATE OR REPLACE FUNCTION fn_session_has_space(p_schedule_id INT, p_mr_no INT)
RETURNS BOOLEAN AS $$
    SELECT s.status = 'active'
       AND s.session_date >= CURRENT_DATE
       AND (SELECT COUNT(*) FROM appointment a
            WHERE a.schedule_id = s.schedule_id AND a.status NOT IN ('cancelled','on_hold')
              AND a.override_reason IS NULL) < s.max_patient
       AND NOT EXISTS (SELECT 1 FROM appointment a
                       WHERE a.schedule_id = s.schedule_id AND a.mr_no = p_mr_no
                         AND a.status NOT IN ('cancelled','on_hold'))
    FROM schedule s WHERE s.schedule_id = p_schedule_id;
$$ LANGUAGE sql STABLE;


-- HELPER: move one appointment into another session (payment + follow-up are kept,
--         because they are linked to the appointment, not to the session)
CREATE OR REPLACE FUNCTION fn_move_appointment(p_appt_id INT, p_new_schedule INT)
RETURNS VOID AS $$
DECLARE v_old INT; v_paid BOOLEAN;
BEGIN
    SELECT schedule_id INTO v_old FROM appointment WHERE appointment_id = p_appt_id;
    v_paid := EXISTS (SELECT 1 FROM payment WHERE appt_id = p_appt_id AND status = 'paid');

    UPDATE appointment
    SET schedule_id      = p_new_schedule,
        slot_no          = (SELECT COALESCE(MAX(slot_no), 0) + 1 FROM appointment WHERE schedule_id = p_new_schedule),
        rescheduled_from = COALESCE(rescheduled_from, v_old),          -- keep the FIRST original session
        override_reason  = NULL,
        status           = CASE WHEN v_paid THEN 'confirmed' ELSE 'booked' END
    WHERE appointment_id = p_appt_id;
END; $$ LANGUAGE plpgsql;


-- SP12: admin cancels a doctor's session (e.g. doctor emergency).
--   Automatically, in one step:
--   1) session -> cancelled (+ reason), no new bookings possible (T2)
--   2) unused DUMMY slots are released
--   3) every booked/confirmed patient is moved to the doctor's NEXT active session with space
--      (if it fills up, the following session, and so on). Payment & follow-up are kept.
--   4) patients that could not be placed -> status 'on_hold' (Needs reschedule list)
--   Returns a summary as JSON, e.g. {"moved": 12, "on_hold": 2, "released_dummy": 1}
CREATE OR REPLACE FUNCTION sp_cancel_session(p_admin_id INT, p_schedule_id INT, p_reason TEXT)
RETURNS JSON AS $$
DECLARE r RECORD; v_target INT; v_doc INT; v_date DATE;
        v_moved INT := 0; v_hold INT := 0; v_dummy INT := 0;
BEGIN
    IF NOT fn_is_admin(p_admin_id) THEN RAISE EXCEPTION 'Only admin can cancel a session'; END IF;
    IF COALESCE(trim(p_reason), '') = '' THEN RAISE EXCEPTION 'Enter a reason for cancelling'; END IF;

    SELECT doc_id, session_date INTO v_doc, v_date FROM schedule
    WHERE schedule_id = p_schedule_id AND status = 'active';
    IF v_doc IS NULL THEN RAISE EXCEPTION 'Session not found or already cancelled'; END IF;
    IF v_date < CURRENT_DATE THEN RAISE EXCEPTION 'Cannot cancel a past session'; END IF;

    UPDATE schedule SET status = 'cancelled', cancel_reason = trim(p_reason) WHERE schedule_id = p_schedule_id;

    -- release unused dummy (emergency reserve) slots
    UPDATE appointment SET status = 'cancelled'
    WHERE schedule_id = p_schedule_id AND is_dummy_slot AND status = 'booked';
    GET DIAGNOSTICS v_dummy = ROW_COUNT;

    -- move real patients in slot order
    FOR r IN SELECT appointment_id, mr_no FROM appointment
             WHERE schedule_id = p_schedule_id AND status IN ('booked','confirmed') AND NOT is_dummy_slot
             ORDER BY slot_no
    LOOP
        SELECT s.schedule_id INTO v_target FROM schedule s
        WHERE s.doc_id = v_doc AND s.schedule_id <> p_schedule_id
          AND s.session_date >= GREATEST(v_date, CURRENT_DATE)
          AND fn_session_has_space(s.schedule_id, r.mr_no)
        ORDER BY s.session_date, s.start_time
        LIMIT 1;

        IF v_target IS NOT NULL THEN
            PERFORM fn_move_appointment(r.appointment_id, v_target);
            v_moved := v_moved + 1;
        ELSE
            UPDATE appointment SET status = 'on_hold' WHERE appointment_id = r.appointment_id;
            v_hold := v_hold + 1;
        END IF;
    END LOOP;

    RETURN json_build_object('moved', v_moved, 'on_hold', v_hold, 'released_dummy', v_dummy);
END; $$ LANGUAGE plpgsql;


-- SP13: reception moves ONE patient to another session of the SAME doctor
--       (patient wants another date, or is on the 'Needs reschedule' list)
CREATE OR REPLACE FUNCTION sp_reschedule_appointment(p_staff_id INT, p_appt_id INT, p_new_schedule INT)
RETURNS VOID AS $$
DECLARE v_status VARCHAR; v_mr INT; v_old_doc INT; v_new_doc INT; v_dummy BOOLEAN;
BEGIN
    SELECT a.status, a.mr_no, a.is_dummy_slot, s.doc_id INTO v_status, v_mr, v_dummy, v_old_doc
    FROM appointment a JOIN schedule s ON s.schedule_id = a.schedule_id
    WHERE a.appointment_id = p_appt_id;

    IF v_status NOT IN ('booked','confirmed','on_hold') OR v_dummy THEN
        RAISE EXCEPTION 'Only booked, confirmed or on-hold patient appointments can be rescheduled';
    END IF;
    SELECT doc_id INTO v_new_doc FROM schedule WHERE schedule_id = p_new_schedule;
    IF v_new_doc IS DISTINCT FROM v_old_doc THEN
        RAISE EXCEPTION 'Reschedule only to the same doctor (fee and follow-up belong to this doctor). For another doctor, cancel and book again.';
    END IF;
    IF NOT fn_session_has_space(p_new_schedule, v_mr) THEN
        RAISE EXCEPTION 'That session is cancelled, in the past, full, or the patient is already booked in it';
    END IF;
    PERFORM fn_move_appointment(p_appt_id, p_new_schedule);
    UPDATE appointment SET staff_id = p_staff_id WHERE appointment_id = p_appt_id;
END; $$ LANGUAGE plpgsql;


-- =====================================================================
-- VIEWS
-- =====================================================================
CREATE OR REPLACE VIEW v_appointment_details AS
SELECT a.appointment_id, a.slot_no, a.status, a.booking_type, a.is_dummy_slot,
       (a.override_reason IS NOT NULL) AS is_extra, a.override_reason, a.created_at,
       p.mr_no, p.full_name AS patient_name, p.age, p.phone, p.guardian,
       d.doc_id, d.full_name AS doctor_name, d.consultation_fee, dp.dept_name,
       s.schedule_id, s.session_date, s.shift, s.start_time, s.end_time,
       st.full_name AS registered_by,
       pay.payment_id, pay.amount, pay.status AS payment_status,
       a.followup_of_visit_id, (a.followup_of_visit_id IS NOT NULL) AS is_followup,
       a.rescheduled_from, rs.session_date AS original_date, rs.cancel_reason AS reschedule_reason,
       s.status AS session_status
FROM appointment a
LEFT JOIN schedule rs ON rs.schedule_id = a.rescheduled_from
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id
JOIN staff st      ON st.staff_id = a.staff_id
LEFT JOIN payment pay ON pay.appt_id = a.appointment_id;

CREATE OR REPLACE VIEW v_schedule_availability AS
SELECT s.schedule_id, s.session_date, s.shift, s.start_time, s.end_time, s.max_patient,
       d.doc_id, d.full_name AS doctor_name, dp.dept_name,
       COUNT(a.appointment_id) FILTER (WHERE a.status NOT IN ('cancelled','on_hold') AND a.override_reason IS NULL) AS booked,
       COUNT(a.appointment_id) FILTER (WHERE a.status = 'booked' AND a.is_dummy_slot) AS dummy_reserved,
       COUNT(a.appointment_id) FILTER (WHERE a.status NOT IN ('cancelled','on_hold') AND a.override_reason IS NOT NULL) AS extra,
       s.max_patient - COUNT(a.appointment_id) FILTER (WHERE a.status NOT IN ('cancelled','on_hold') AND a.override_reason IS NULL) AS slots_left,
       s.status, s.cancel_reason, d.dept_id,
       EXTRACT(ISODOW FROM s.session_date)::INT AS weekday,          -- 1 = Mon ... 7 = Sun
       COUNT(a.appointment_id) FILTER (WHERE a.status = 'on_hold') AS on_hold
FROM schedule s
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id
LEFT JOIN appointment a ON a.schedule_id = s.schedule_id
GROUP BY s.schedule_id, d.doc_id, dp.dept_name;

CREATE OR REPLACE VIEW v_payment_details AS
SELECT pay.payment_id, pay.appt_id, pay.amount, pay.payer_type, pay.status, pay.paid_at, pay.reversed_at,
       p.mr_no, p.full_name AS patient_name, d.full_name AS doctor_name, s.session_date,
       c.full_name AS confirmed_by, r.full_name AS reversed_by_name
FROM payment pay
JOIN appointment a ON a.appointment_id = pay.appt_id
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN staff c       ON c.staff_id = pay.staff_id
LEFT JOIN staff r  ON r.staff_id = pay.reversed_by;

CREATE OR REPLACE VIEW v_visit_details AS
SELECT v.*, p.mr_no, p.full_name AS patient_name, p.age, p.guardian,
       d.doc_id, d.full_name AS doctor_name, dp.dept_name, u.full_name AS updated_by_name
FROM visit v
LEFT JOIN doctor u ON u.doc_id = v.updated_by
JOIN appointment a ON a.appointment_id = v.appt_id
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id;

-- doctor / staff lists WITHOUT password_hash (the website reads these)
CREATE OR REPLACE VIEW v_doctors AS
SELECT d.doc_id, d.full_name, d.qualification, d.exp_years, d.consultation_fee, d.status,
       d.dept_id, dp.dept_name, d.username
FROM doctor d JOIN department dp ON dp.dept_id = d.dept_id;

CREATE OR REPLACE VIEW v_staff AS
SELECT staff_id, full_name, role, shift, username, status FROM staff;

-- Follow-ups that are still valid (date not passed) and not used yet.
-- Reception searches a patient -> sees "Free follow-up with Dr X until <date>".
CREATE OR REPLACE VIEW v_followup_due AS
SELECT v.visit_id, v.visit_date, v.follow_up_by, v.diagnosis,
       a.mr_no, p.full_name AS patient_name, p.phone,
       d.doc_id, d.full_name AS doctor_name, dp.dept_name
FROM visit v
JOIN appointment a ON a.appointment_id = v.appt_id
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id
WHERE v.follow_up_by >= CURRENT_DATE
  AND NOT EXISTS (SELECT 1 FROM appointment x
                  WHERE x.followup_of_visit_id = v.visit_id AND x.status <> 'cancelled');

CREATE OR REPLACE VIEW v_visit_edit_history AS
SELECT h.*, d.full_name AS edited_by_name
FROM visit_edit_history h
JOIN doctor d ON d.doc_id = h.edited_by;
