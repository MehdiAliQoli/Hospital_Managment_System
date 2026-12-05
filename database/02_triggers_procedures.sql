-- =====================================================================
-- 02_triggers_procedures.sql
-- Run this AFTER 01_schema.sql in the Supabase SQL Editor.
--
-- NOTE: Supabase's JS client calls database code with  supabase.rpc('name', {...}).
-- rpc() can only call FUNCTIONS, not PostgreSQL "PROCEDURE"s.
-- So every stored procedure here is written as a FUNCTION (prefix sp_).
-- It does the same job as a stored procedure.
-- =====================================================================


-- ---------------------------------------------------------------------
-- TRIGGER 1: Doctor must be active to get a schedule
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_fn_schedule_doctor_active()
RETURNS TRIGGER AS $$
BEGIN
    IF (SELECT status FROM doctor WHERE doc_id = NEW.doc_id) <> 'active' THEN
        RAISE EXCEPTION 'Doctor % is not active, cannot create a schedule', NEW.doc_id;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_schedule_doctor_active
BEFORE INSERT OR UPDATE ON schedule
FOR EACH ROW EXECUTE FUNCTION trg_fn_schedule_doctor_active();


-- ---------------------------------------------------------------------
-- TRIGGER 2: Appointment booking rules (runs BEFORE every new appointment)
--   a) a patient cannot book the same session twice
--   b) session full (max_patient)  -> blocked, unless override_reason given
--      (an override booking is marked as a dummy/extra slot)
--   c) slot_no is given automatically (next free number)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_fn_appointment_rules()
RETURNS TRIGGER AS $$
DECLARE
    v_booked INT;
    v_max    INT;
BEGIN
    -- a) same patient, same session, not cancelled
    IF EXISTS (SELECT 1 FROM appointment
               WHERE schedule_id = NEW.schedule_id
                 AND mr_no = NEW.mr_no
                 AND status <> 'cancelled') THEN
        RAISE EXCEPTION 'Patient % already has an appointment in this session', NEW.mr_no;
    END IF;

    -- b) capacity check (dummy slots do not count)
    SELECT COUNT(*) INTO v_booked FROM appointment
    WHERE schedule_id = NEW.schedule_id AND status <> 'cancelled' AND is_dummy_slot = FALSE;

    SELECT max_patient INTO v_max FROM schedule WHERE schedule_id = NEW.schedule_id;

    IF v_booked >= v_max THEN
        IF NEW.override_reason IS NULL OR trim(NEW.override_reason) = '' THEN
            RAISE EXCEPTION 'Session is full (% of % booked). Give an override reason to add an extra patient.', v_booked, v_max;
        END IF;
        NEW.is_dummy_slot := TRUE;   -- extra patient beyond capacity
    END IF;

    -- c) next slot number
    SELECT COALESCE(MAX(slot_no), 0) + 1 INTO NEW.slot_no
    FROM appointment WHERE schedule_id = NEW.schedule_id;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_appointment_rules
BEFORE INSERT ON appointment
FOR EACH ROW EXECUTE FUNCTION trg_fn_appointment_rules();


-- ---------------------------------------------------------------------
-- TRIGGER 3: A visit can only be made for a 'booked' appointment
-- TRIGGER 4: After a visit is saved, the appointment becomes 'completed'
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_fn_visit_check()
RETURNS TRIGGER AS $$
BEGIN
    IF (SELECT status FROM appointment WHERE appointment_id = NEW.appt_id) <> 'booked' THEN
        RAISE EXCEPTION 'Appointment % is not in booked state', NEW.appt_id;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_visit_check
BEFORE INSERT ON visit
FOR EACH ROW EXECUTE FUNCTION trg_fn_visit_check();

CREATE OR REPLACE FUNCTION trg_fn_visit_complete_appt()
RETURNS TRIGGER AS $$
BEGIN
    UPDATE appointment SET status = 'completed' WHERE appointment_id = NEW.appt_id;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_visit_complete_appt
AFTER INSERT ON visit
FOR EACH ROW EXECUTE FUNCTION trg_fn_visit_complete_appt();


-- ---------------------------------------------------------------------
-- TRIGGER 5: Payment amount defaults to the doctor's consultation fee
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_fn_payment_default_amount()
RETURNS TRIGGER AS $$
BEGIN
    IF NEW.amount IS NULL THEN
        SELECT d.consultation_fee INTO NEW.amount
        FROM visit v
        JOIN appointment a ON a.appointment_id = v.appt_id
        JOIN schedule s    ON s.schedule_id    = a.schedule_id
        JOIN doctor d      ON d.doc_id         = s.doc_id
        WHERE v.visit_id = NEW.visit_id;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_payment_default_amount
BEFORE INSERT ON payment
FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_default_amount();


-- ---------------------------------------------------------------------
-- TRIGGER 6: Payment reversal guard
--   - amount / visit can never be edited after payment
--   - a reversed payment cannot be reversed again
--   - reversed_at is filled in automatically
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_fn_payment_guard()
RETURNS TRIGGER AS $$
BEGIN
    IF NEW.amount <> OLD.amount OR NEW.visit_id <> OLD.visit_id THEN
        RAISE EXCEPTION 'Amount or visit of a payment cannot be changed';
    END IF;

    IF OLD.status = 'reversed' THEN
        RAISE EXCEPTION 'Payment % is already reversed', OLD.payment_id;
    END IF;

    IF NEW.status = 'reversed' THEN
        IF NEW.reversed_by IS NULL THEN
            RAISE EXCEPTION 'reversed_by (staff) is required to reverse a payment';
        END IF;
        NEW.reversed_at := CURRENT_TIMESTAMP;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_payment_guard
BEFORE UPDATE ON payment
FOR EACH ROW EXECUTE FUNCTION trg_fn_payment_guard();


-- ---------------------------------------------------------------------
-- TRIGGER 7: Single-admin & staff normalization guard
--   - Normalizes role and username to lowercase trimmed values
--   - Enforces at most ONE admin in the system
--   - Prevents deleting or downgrading the single admin account
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION trg_fn_staff_single_admin_guard()
RETURNS TRIGGER AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        IF LOWER(OLD.role) = 'admin' THEN
            RAISE EXCEPTION 'The single admin account cannot be deleted';
        END IF;
        RETURN OLD;
    END IF;

    NEW.role := LOWER(TRIM(NEW.role));
    NEW.username := LOWER(TRIM(NEW.username));

    IF NEW.role = '' THEN
        RAISE EXCEPTION 'Staff role is required';
    END IF;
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
        IF NEW.role = 'admin' AND LOWER(OLD.role) <> 'admin'
           AND EXISTS (SELECT 1 FROM staff WHERE LOWER(role) = 'admin' AND staff_id <> OLD.staff_id) THEN
            RAISE EXCEPTION 'Only one admin is allowed in the system';
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_staff_single_admin_guard
BEFORE INSERT OR UPDATE OR DELETE ON staff
FOR EACH ROW EXECUTE FUNCTION trg_fn_staff_single_admin_guard();


-- =====================================================================
-- STORED PROCEDURES (as functions, called from JS with supabase.rpc)
-- =====================================================================

-- SP 1: Book an appointment. Returns the new appointment_id.
CREATE OR REPLACE FUNCTION sp_book_appointment(
    p_schedule_id INT, p_mr_no INT, p_staff_id INT,
    p_booking_type VARCHAR DEFAULT 'walk-in',
    p_override_reason TEXT DEFAULT NULL)
RETURNS INT AS $$
DECLARE v_id INT;
BEGIN
    INSERT INTO appointment (schedule_id, mr_no, staff_id, slot_no, booking_type, override_reason)
    VALUES (p_schedule_id, p_mr_no, p_staff_id, 0, p_booking_type, NULLIF(p_override_reason, ''))
    RETURNING appointment_id INTO v_id;      -- slot_no 0 is replaced by trigger 2
    RETURN v_id;
END;
$$ LANGUAGE plpgsql;


-- SP 2: Cancel an appointment (only if still booked).
CREATE OR REPLACE FUNCTION sp_cancel_appointment(p_appt_id INT)
RETURNS VOID AS $$
BEGIN
    UPDATE appointment SET status = 'cancelled'
    WHERE appointment_id = p_appt_id AND status = 'booked';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Appointment % cannot be cancelled (not booked)', p_appt_id;
    END IF;
END;
$$ LANGUAGE plpgsql;


-- SP 3: Record the doctor's visit. Returns visit_id.
CREATE OR REPLACE FUNCTION sp_record_visit(
    p_appt_id INT, p_visit_type VARCHAR, p_diagnosis TEXT,
    p_prescription TEXT, p_notes TEXT, p_follow_up DATE)
RETURNS INT AS $$
DECLARE v_id INT;
BEGIN
    INSERT INTO visit (appt_id, visit_type, diagnosis, prescription_text, report_notes, follow_up_by)
    VALUES (p_appt_id, p_visit_type, p_diagnosis, p_prescription, p_notes, p_follow_up)
    RETURNING visit_id INTO v_id;
    RETURN v_id;
END;
$$ LANGUAGE plpgsql;


-- SP 4: Collect payment for a visit (amount comes from trigger 5). Returns payment_id.
CREATE OR REPLACE FUNCTION sp_collect_payment(p_visit_id INT, p_staff_id INT, p_payer_type VARCHAR)
RETURNS INT AS $$
DECLARE v_id INT;
BEGIN
    INSERT INTO payment (visit_id, staff_id, amount, payer_type)
    VALUES (p_visit_id, p_staff_id, NULL, p_payer_type)
    RETURNING payment_id INTO v_id;
    RETURN v_id;
EXCEPTION WHEN not_null_violation THEN
    RAISE EXCEPTION 'Visit % not found', p_visit_id;
END;
$$ LANGUAGE plpgsql;


-- SP 5: Reverse a payment (trigger 6 checks the rules).
CREATE OR REPLACE FUNCTION sp_reverse_payment(p_payment_id INT, p_staff_id INT)
RETURNS VOID AS $$
BEGIN
    UPDATE payment SET status = 'reversed', reversed_by = p_staff_id
    WHERE payment_id = p_payment_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Payment % not found', p_payment_id;
    END IF;
END;
$$ LANGUAGE plpgsql;


-- SP 6: Authenticate a staff member or admin and issue a session token.
CREATE OR REPLACE FUNCTION sp_login(p_username VARCHAR, p_password TEXT)
RETURNS TABLE (
    staff_id       INT,
    full_name      VARCHAR,
    role           VARCHAR,
    shift          VARCHAR,
    username       VARCHAR,
    session_token  TEXT
)
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_staff  staff%ROWTYPE;
    v_token  TEXT;
BEGIN
    IF p_username IS NULL OR trim(p_username) = '' OR p_password IS NULL OR p_password = '' THEN
        RAISE EXCEPTION 'Username and password are required';
    END IF;

    SELECT * INTO v_staff
    FROM staff s
    WHERE LOWER(s.username) = LOWER(TRIM(p_username));

    IF NOT FOUND OR v_staff.password_hash <> crypt(p_password, v_staff.password_hash) THEN
        RAISE EXCEPTION 'Invalid username or password';
    END IF;

    DELETE FROM staff_session WHERE expires_at < CURRENT_TIMESTAMP;

    v_token := encode(gen_random_bytes(32), 'hex');
    INSERT INTO staff_session (token, staff_id) VALUES (v_token, v_staff.staff_id);

    RETURN QUERY
    SELECT v_staff.staff_id, v_staff.full_name, v_staff.role, v_staff.shift, v_staff.username, v_token;
END;
$$ LANGUAGE plpgsql;


-- SP 7: Validate an existing session token on page load.
CREATE OR REPLACE FUNCTION sp_validate_session(p_session_token TEXT)
RETURNS TABLE (
    staff_id   INT,
    full_name  VARCHAR,
    role       VARCHAR,
    shift      VARCHAR,
    username   VARCHAR
)
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    IF p_session_token IS NULL OR trim(p_session_token) = '' THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT st.staff_id, st.full_name, st.role, st.shift, st.username
    FROM staff_session ss
    JOIN staff st ON st.staff_id = ss.staff_id
    WHERE ss.token = p_session_token
      AND ss.expires_at > CURRENT_TIMESTAMP;
END;
$$ LANGUAGE plpgsql;


-- SP 8: Log out (invalidate session token).
CREATE OR REPLACE FUNCTION sp_logout(p_session_token TEXT)
RETURNS VOID
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    DELETE FROM staff_session WHERE token = p_session_token;
END;
$$ LANGUAGE plpgsql;


-- Internal helper: verify the caller has an active admin session.
CREATE OR REPLACE FUNCTION fn_require_admin(p_session_token TEXT)
RETURNS INT
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE
    v_staff_id  INT;
    v_role      VARCHAR;
BEGIN
    IF p_session_token IS NULL OR trim(p_session_token) = '' THEN
        RAISE EXCEPTION 'Session expired or invalid. Please log in again.';
    END IF;

    SELECT st.staff_id, st.role INTO v_staff_id, v_role
    FROM staff_session ss
    JOIN staff st ON st.staff_id = ss.staff_id
    WHERE ss.token = p_session_token
      AND ss.expires_at > CURRENT_TIMESTAMP;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Session expired or invalid. Please log in again.';
    END IF;

    IF LOWER(v_role) <> 'admin' THEN
        RAISE EXCEPTION 'Unauthorized: only the admin can manage staff';
    END IF;

    RETURN v_staff_id;
END;
$$ LANGUAGE plpgsql;


-- SP 9: List staff members (admin only, never exposes password_hash).
CREATE OR REPLACE FUNCTION sp_list_staff(p_session_token TEXT)
RETURNS TABLE (
    staff_id   INT,
    full_name  VARCHAR,
    role       VARCHAR,
    shift      VARCHAR,
    username   VARCHAR
)
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    PERFORM fn_require_admin(p_session_token);

    RETURN QUERY
    SELECT st.staff_id, st.full_name, st.role, st.shift, st.username
    FROM staff st
    ORDER BY st.staff_id;
END;
$$ LANGUAGE plpgsql;


-- SP 10: Add a new non-admin staff member (admin only). Returns staff_id.
CREATE OR REPLACE FUNCTION sp_add_staff(
    p_session_token  TEXT,
    p_full_name      VARCHAR,
    p_role           VARCHAR,
    p_shift          VARCHAR,
    p_username       VARCHAR,
    p_password       TEXT
)
RETURNS INT
SECURITY DEFINER
SET search_path = public, extensions
AS $$
DECLARE v_id INT;
BEGIN
    PERFORM fn_require_admin(p_session_token);

    IF p_full_name IS NULL OR trim(p_full_name) = '' THEN
        RAISE EXCEPTION 'Full name is required';
    END IF;
    IF p_username IS NULL OR trim(p_username) = '' THEN
        RAISE EXCEPTION 'Username is required';
    END IF;
    IF p_password IS NULL OR length(trim(p_password)) < 4 THEN
        RAISE EXCEPTION 'Password must be at least 4 characters';
    END IF;
    IF LOWER(TRIM(p_role)) = 'admin' THEN
        RAISE EXCEPTION 'Only one admin is allowed in the system';
    END IF;

    INSERT INTO staff (full_name, role, shift, username, password_hash)
    VALUES (trim(p_full_name), LOWER(TRIM(p_role)), NULLIF(trim(p_shift), ''), LOWER(TRIM(p_username)), crypt(p_password, gen_salt('bf')))
    RETURNING staff_id INTO v_id;

    RETURN v_id;
EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'Username "%" is already taken', LOWER(TRIM(p_username));
END;
$$ LANGUAGE plpgsql;


-- SP 11: Delete a non-admin staff member (admin only).
CREATE OR REPLACE FUNCTION sp_delete_staff(p_session_token TEXT, p_target_staff_id INT)
RETURNS VOID
SECURITY DEFINER
SET search_path = public, extensions
AS $$
BEGIN
    PERFORM fn_require_admin(p_session_token);

    DELETE FROM staff WHERE staff_id = p_target_staff_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Staff member % not found', p_target_staff_id;
    END IF;
END;
$$ LANGUAGE plpgsql;


-- =====================================================================
-- VIEWS (read-only joined data for the UI)
-- =====================================================================

CREATE OR REPLACE VIEW v_appointment_details AS
SELECT a.appointment_id, a.slot_no, a.status, a.booking_type, a.is_dummy_slot,
       a.override_reason, a.created_at,
       p.mr_no, p.full_name AS patient_name, p.phone,
       d.doc_id, d.full_name AS doctor_name, dp.dept_name,
       s.schedule_id, s.session_date, s.start_time, s.end_time,
       st.full_name AS registered_by
FROM appointment a
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id
JOIN staff st      ON st.staff_id = a.staff_id;

CREATE OR REPLACE VIEW v_schedule_availability AS
SELECT s.schedule_id, s.session_date, s.shift, s.start_time, s.end_time, s.max_patient,
       d.doc_id, d.full_name AS doctor_name, dp.dept_name,
       COUNT(a.appointment_id) FILTER (WHERE a.status <> 'cancelled' AND NOT a.is_dummy_slot) AS booked,
       s.max_patient - COUNT(a.appointment_id) FILTER (WHERE a.status <> 'cancelled' AND NOT a.is_dummy_slot) AS slots_left
FROM schedule s
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id
LEFT JOIN appointment a ON a.schedule_id = s.schedule_id
GROUP BY s.schedule_id, d.doc_id, dp.dept_name;

CREATE OR REPLACE VIEW v_payment_details AS
SELECT pay.payment_id, pay.amount, pay.payer_type, pay.status, pay.paid_at, pay.reversed_at,
       v.visit_id, p.full_name AS patient_name, d.full_name AS doctor_name,
       c.full_name AS collected_by, r.full_name AS reversed_by_name
FROM payment pay
JOIN visit v       ON v.visit_id = pay.visit_id
JOIN appointment a ON a.appointment_id = v.appt_id
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN staff c       ON c.staff_id = pay.staff_id
LEFT JOIN staff r  ON r.staff_id = pay.reversed_by;
