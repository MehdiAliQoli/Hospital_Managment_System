-- =====================================================================
-- 07_upgrade_rules_and_audit.sql
-- Run this in Supabase SQL Editor to apply the 4 new rules without
-- wiping existing data:
--   1. Only dummy patients (is_dummy = TRUE) can be deleted
--   2. Doctors cannot record visits for future appointments
--   3. Visit edits log exact old vs new field changes in visit_edit_history
-- =====================================================================

-- 1. Protect real patients from deletion and safely remove dummy reservations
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
END; $$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions;

DROP TRIGGER IF EXISTS trg_patient_protect_real ON patient;
CREATE TRIGGER trg_patient_protect_real BEFORE DELETE ON patient
FOR EACH ROW EXECUTE FUNCTION trg_fn_patient_protect_real();

-- 2. Block recording a visit for a future appointment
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
END; $$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions;

-- 3. Immutable visit edit history table + trigger + view
CREATE TABLE IF NOT EXISTS visit_edit_history (
    history_id        SERIAL PRIMARY KEY,
    visit_id          INT NOT NULL REFERENCES visit(visit_id) ON DELETE CASCADE,
    edited_by         INT NOT NULL REFERENCES doctor(doc_id),
    edited_at         TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    old_visit_type    VARCHAR(10),
    new_visit_type    VARCHAR(10),
    old_diagnosis     TEXT,
    new_diagnosis     TEXT,
    old_prescription  TEXT,
    new_prescription  TEXT,
    old_report_notes  TEXT,
    new_report_notes  TEXT,
    old_follow_up_by  DATE,
    new_follow_up_by  DATE
);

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
END; $$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, extensions;

CREATE OR REPLACE VIEW v_visit_edit_history AS
SELECT h.*, d.full_name AS edited_by_name
FROM visit_edit_history h
JOIN doctor d ON d.doc_id = h.edited_by;

ALTER TABLE visit_edit_history ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS demo_all ON visit_edit_history;
REVOKE ALL ON visit_edit_history FROM anon;
GRANT SELECT ON v_visit_edit_history TO anon;
