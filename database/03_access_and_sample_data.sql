-- =====================================================================
-- 03_access_and_sample_data.sql   (run after 02)
-- =====================================================================

-- PART A: permissions for the website (Supabase "anon" role)
-- RLS is switched on with an allow-all policy (course demo only).
DO $$
DECLARE t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY['department','patient','doctor','staff','schedule','appointment','visit','payment']
    LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('DROP POLICY IF EXISTS demo_all ON %I', t);
        EXECUTE format('CREATE POLICY demo_all ON %I FOR ALL TO anon USING (true) WITH CHECK (true)', t);
    END LOOP;
END $$;

GRANT USAGE ON SCHEMA public TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON department, patient, schedule, appointment, visit, payment TO anon;
GRANT SELECT ON v_appointment_details, v_schedule_availability, v_payment_details,
                v_visit_details, v_doctors, v_staff, v_followup_due, v_visit_edit_history TO anon;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO anon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO anon;

-- The website can NOT read doctor/staff tables directly (password_hash is there),
-- nor modify visit_edit_history directly (immutable legal audit log).
ALTER TABLE visit_edit_history ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS demo_all ON visit_edit_history;
REVOKE ALL ON doctor, staff, visit_edit_history FROM anon;

-- All our functions/triggers run as the owner (SECURITY DEFINER), so they can
-- still read doctor fees, staff roles and passwords on the website's behalf.
DO $$
DECLARE f RECORD;
BEGIN
    FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p
             JOIN pg_namespace n ON n.oid = p.pronamespace
             WHERE n.nspname = 'public' AND (p.proname LIKE 'sp\_%' OR p.proname LIKE 'trg\_fn\_%' OR p.proname LIKE 'fn\_%')
    LOOP
        EXECUTE format('ALTER FUNCTION %s SECURITY DEFINER SET search_path = public, extensions', f.sig);
    END LOOP;
END $$;


-- PART B: sample data. Every sample password is  pass123
INSERT INTO department (dept_name) VALUES ('General Medicine'), ('Pediatrics'), ('Cardiology');

INSERT INTO staff (full_name, role, shift, username, password_hash) VALUES
('Usman Tariq', 'admin',        'morning', 'admin',     extensions.crypt('pass123', extensions.gen_salt('bf'))),
('Hamza Ali',   'receptionist', 'morning', 'reception', extensions.crypt('pass123', extensions.gen_salt('bf'))),
('Fatima Noor', 'receptionist', 'evening', 'fatima',    extensions.crypt('pass123', extensions.gen_salt('bf')));

INSERT INTO doctor (full_name, qualification, exp_years, consultation_fee, dept_id, username, password_hash) VALUES
('Dr. Ayesha Khan', 'MBBS, FCPS',          12, 2500, 1, 'dr.ayesha', extensions.crypt('pass123', extensions.gen_salt('bf'))),
('Dr. Bilal Ahmed', 'MBBS, MCPS',           6, 1800, 2, 'dr.bilal',  extensions.crypt('pass123', extensions.gen_salt('bf'))),
('Dr. Sara Malik',  'MBBS, FCPS (Cardio)', 15, 4000, 3, 'dr.sara',   extensions.crypt('pass123', extensions.gen_salt('bf')));

INSERT INTO patient (full_name, age, marital_status, guardian, phone) VALUES
('Ali Raza',       34, 'married', NULL,          '0300-1234567'),
('Zainab Hussain',  8, 'single',  'Hussain Ali', '0321-7654321'),
('Kamran Shah',    61, 'married', NULL,          '0333-1112223');

-- dummy patient used to reserve emergency slots
INSERT INTO patient (full_name, is_dummy) VALUES ('EMERGENCY RESERVE', TRUE);

INSERT INTO schedule (doc_id, session_date, shift, start_time, end_time, max_patient) VALUES
(1, CURRENT_DATE,     'morning', '09:00', '12:00', 3),
(2, CURRENT_DATE,     'morning', '10:00', '13:00', 2),
(3, CURRENT_DATE + 1, 'evening', '17:00', '20:00', 5);

-- Ali: booked + paid + visited.  Zainab: booked + paid.  Kamran: booked, unpaid.
SELECT sp_book_appointment(1, 1, 2, 'walk-in', NULL);
SELECT sp_confirm_payment(1, 2, 'self');
SELECT sp_record_visit(1, 1, 'new', 'Viral fever', 'Paracetamol 500mg x 3 days', 'Rest, fluids', CURRENT_DATE + 7);
SELECT sp_book_appointment(2, 2, 2, 'phone', NULL);
SELECT sp_confirm_payment(2, 2, 'self');
SELECT sp_book_appointment(1, 3, 2, 'walk-in', NULL);
-- reserve 1 emergency (DUMMY) slot in Dr. Ayesha's session
SELECT sp_book_appointment(1, 4, 2, 'walk-in', NULL);

-- weekly schedules for the next 4 weeks (admin = staff 1)
SELECT sp_generate_schedule(1, 1, ARRAY[1,3,5], 'morning', '09:00', '12:00', 3, CURRENT_DATE, CURRENT_DATE + 28);  -- Dr. Ayesha: Mon Wed Fri
SELECT sp_generate_schedule(1, 2, ARRAY[2,4],   'evening', '17:00', '20:00', 5, CURRENT_DATE, CURRENT_DATE + 28);  -- Dr. Bilal: Tue Thu
SELECT sp_generate_schedule(1, 3, ARRAY[6],     'morning', '10:00', '13:00', 5, CURRENT_DATE, CURRENT_DATE + 28);  -- Dr. Sara: Sat
