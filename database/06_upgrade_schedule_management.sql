-- =====================================================================
-- 06_upgrade_schedule_management.sql
-- Weekly schedule generation + cancel session with automatic reschedule.
-- Run ONLY on an existing database that already has 01-05 (keeps data).
-- A fresh database just runs 01, 02, 03.
-- =====================================================================

-- 1) table changes
ALTER TABLE schedule ADD COLUMN IF NOT EXISTS status VARCHAR(10) NOT NULL DEFAULT 'active';
ALTER TABLE schedule ADD COLUMN IF NOT EXISTS cancel_reason TEXT;
ALTER TABLE schedule DROP CONSTRAINT IF EXISTS schedule_status_check;
ALTER TABLE schedule ADD CONSTRAINT schedule_status_check CHECK (status IN ('active','cancelled'));

ALTER TABLE appointment ADD COLUMN IF NOT EXISTS rescheduled_from INT REFERENCES schedule(schedule_id);
ALTER TABLE appointment DROP CONSTRAINT IF EXISTS appointment_status_check;
ALTER TABLE appointment ADD CONSTRAINT appointment_status_check
    CHECK (status IN ('booked','confirmed','completed','cancelled','on_hold'));

-- 2) functions (same code as 02)
CREATE OR REPLACE FUNCTION trg_fn_schedule_doctor_active() RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND NEW.doc_id = OLD.doc_id THEN RETURN NEW; END IF;
    IF (SELECT status FROM doctor WHERE doc_id = NEW.doc_id) <> 'active' THEN
        RAISE EXCEPTION 'Doctor is inactive, cannot add a schedule';
    END IF;
    RETURN NEW;
END; $$ LANGUAGE plpgsql;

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

-- 3) views (dropped and re-created because new columns were added)
DROP VIEW IF EXISTS v_appointment_details;
DROP VIEW IF EXISTS v_schedule_availability;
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

-- 4) permissions
GRANT SELECT ON v_appointment_details, v_schedule_availability TO anon;
DO $$
DECLARE f RECORD;
BEGIN
    FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'public' AND (p.proname LIKE 'sp\_%' OR p.proname LIKE 'trg\_fn\_%' OR p.proname LIKE 'fn\_%')
    LOOP
        EXECUTE format('ALTER FUNCTION %s SECURITY DEFINER SET search_path = public, extensions', f.sig);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO anon', f.sig);
    END LOOP;
END $$;
