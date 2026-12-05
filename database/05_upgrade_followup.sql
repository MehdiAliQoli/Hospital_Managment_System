-- =====================================================================
-- 05_upgrade_followup.sql
-- FREE FOLLOW-UP feature. Run this ONLY on a database that already has
-- 01-04 applied (keeps your data). A fresh database just runs 01, 02, 03.
-- =====================================================================

-- 1) new column + FK (skip if already there)
ALTER TABLE appointment ADD COLUMN IF NOT EXISTS followup_of_visit_id INT;
DO $$ BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'fk_appointment_followup_visit') THEN
        ALTER TABLE appointment ADD CONSTRAINT fk_appointment_followup_visit
            FOREIGN KEY (followup_of_visit_id) REFERENCES visit(visit_id);
    END IF;
END $$;

-- 2) allow payer_type 'followup'
ALTER TABLE payment DROP CONSTRAINT IF EXISTS payment_payer_type_check;
ALTER TABLE payment ADD CONSTRAINT payment_payer_type_check
    CHECK (payer_type IN ('self','panel','free','followup'));

-- 3) functions (same code as in 02)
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


CREATE OR REPLACE FUNCTION trg_fn_appointment_rules() RETURNS TRIGGER AS $$
DECLARE v_booked INT; v_max INT; v_date DATE; v_dummy BOOLEAN;
BEGIN
    SELECT max_patient, session_date INTO v_max, v_date FROM schedule WHERE schedule_id = NEW.schedule_id;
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
    WHERE schedule_id = NEW.schedule_id AND status <> 'cancelled' AND override_reason IS NULL;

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


-- 4) views
CREATE OR REPLACE VIEW v_appointment_details AS
SELECT a.appointment_id, a.slot_no, a.status, a.booking_type, a.is_dummy_slot,
       (a.override_reason IS NOT NULL) AS is_extra, a.override_reason, a.created_at,
       p.mr_no, p.full_name AS patient_name, p.age, p.phone, p.guardian,
       d.doc_id, d.full_name AS doctor_name, d.consultation_fee, dp.dept_name,
       s.schedule_id, s.session_date, s.shift, s.start_time, s.end_time,
       st.full_name AS registered_by,
       pay.payment_id, pay.amount, pay.status AS payment_status,
       a.followup_of_visit_id, (a.followup_of_visit_id IS NOT NULL) AS is_followup
FROM appointment a
JOIN patient p     ON p.mr_no = a.mr_no
JOIN schedule s    ON s.schedule_id = a.schedule_id
JOIN doctor d      ON d.doc_id = s.doc_id
JOIN department dp ON dp.dept_id = d.dept_id
JOIN staff st      ON st.staff_id = a.staff_id
LEFT JOIN payment pay ON pay.appt_id = a.appointment_id;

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

-- 5) permissions
GRANT SELECT ON v_appointment_details, v_followup_due TO anon;
GRANT EXECUTE ON FUNCTION fn_find_followup(INT, INT, INT) TO anon;
ALTER FUNCTION fn_find_followup(INT, INT, INT) SECURITY DEFINER SET search_path = public, extensions;
ALTER FUNCTION trg_fn_appointment_rules() SECURITY DEFINER SET search_path = public, extensions;
ALTER FUNCTION trg_fn_payment_before_insert() SECURITY DEFINER SET search_path = public, extensions;
ALTER FUNCTION sp_assign_dummy_slot(INT, INT, INT) SECURITY DEFINER SET search_path = public, extensions;
