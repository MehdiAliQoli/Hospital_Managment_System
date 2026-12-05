-- =====================================================================
-- 03_access_and_sample_data.sql   (run AFTER 02)
-- =====================================================================

-- ---------------------------------------------------------------------
-- PART A: Row Level Security (RLS) and role permissions.
-- Operational tables are accessible to the app; `staff` and
-- `staff_session` are locked down so only SECURITY DEFINER RPCs
-- (sp_login, sp_list_staff, sp_add_staff, sp_delete_staff) can touch them.
-- ---------------------------------------------------------------------
DO $$
DECLARE t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY['department','patient','doctor','schedule',
                             'appointment','visit','payment']
    LOOP
        EXECUTE format('ALTER TABLE %I ENABLE ROW LEVEL SECURITY', t);
        EXECUTE format('DROP POLICY IF EXISTS demo_all ON %I', t);
        EXECUTE format('CREATE POLICY demo_all ON %I FOR ALL TO anon USING (true) WITH CHECK (true)', t);
    END LOOP;
END $$;

ALTER TABLE staff ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS demo_all ON staff;
ALTER TABLE staff_session ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS demo_all ON staff_session;

GRANT USAGE ON SCHEMA public TO anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON department, patient, doctor, schedule, appointment, visit, payment TO anon;
GRANT SELECT ON v_appointment_details, v_schedule_availability, v_payment_details TO anon;
REVOKE ALL ON staff, staff_session FROM anon;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO anon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO anon;
REVOKE ALL ON FUNCTION fn_require_admin(TEXT) FROM PUBLIC, anon;


-- ---------------------------------------------------------------------
-- PART B: Sample data to test the app
-- ---------------------------------------------------------------------
INSERT INTO department (dept_name) VALUES ('General Medicine'), ('Pediatrics'), ('Cardiology');

INSERT INTO doctor (full_name, qualification, exp_years, consultation_fee, dept_id) VALUES
('Dr. Ayesha Khan', 'MBBS, FCPS', 12, 2500, 1),
('Dr. Bilal Ahmed', 'MBBS, MCPS', 6, 1800, 2),
('Dr. Sara Malik',  'MBBS, FCPS (Cardio)', 15, 4000, 3);

INSERT INTO staff (full_name, role, shift, username, password_hash) VALUES
('Hamza Ali',   'receptionist', 'morning', 'hamza',  crypt('hamza123',  gen_salt('bf'))),
('Fatima Noor', 'cashier',      'morning', 'fatima', crypt('fatima123', gen_salt('bf'))),
('Usman Tariq', 'admin',        'evening', 'usman',  crypt('admin123',  gen_salt('bf')));

INSERT INTO patient (full_name, age, marital_status, guardian, phone) VALUES
('Ali Raza',      34, 'married', NULL,          '0300-1234567'),
('Zainab Hussain', 8, 'single',  'Hussain Ali', '0321-7654321'),
('Kamran Shah',   61, 'married', NULL,          '0333-1112223');

INSERT INTO schedule (doc_id, session_date, shift, start_time, end_time, max_patient) VALUES
(1, CURRENT_DATE,     'morning', '09:00', '12:00', 3),
(2, CURRENT_DATE,     'morning', '10:00', '13:00', 2),
(3, CURRENT_DATE + 1, 'evening', '17:00', '20:00', 5);

SELECT sp_book_appointment(1, 1, 1, 'walk-in', NULL);
SELECT sp_book_appointment(2, 2, 1, 'phone',   NULL);
SELECT sp_record_visit(1, 'new', 'Viral fever', 'Paracetamol 500mg x 3 days', 'Rest, fluids', CURRENT_DATE + 7);
SELECT sp_collect_payment(1, 2, 'self');
