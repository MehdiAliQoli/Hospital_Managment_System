# Hospital OPD System – Database Logic Explained

## 1. Folder layout
```
database/
  01_schema.sql                  tables, PK, FK, CHECK, UNIQUE, uq_single_admin
  02_triggers_procedures.sql     7 triggers, 11 stored procedures, 3 views
  03_access_and_sample_data.sql  Supabase RLS permissions + test data
  04_upgrade_auth.sql            optional upgrade script for an existing DB
frontend/
  index.html   all screens (tabs)
  style.css    design
  config.js    Supabase connection (step-by-step comments)
  app.js       screen logic + every SQL call
```
Run the three SQL files in order in the Supabase SQL Editor, put the URL and anon key in `config.js`, then open `index.html` with Live Server.

## 2. How the app connects to PostgreSQL
Supabase hosts a PostgreSQL database and puts a REST API (PostgREST) in front of it.
The frontend loads `supabase-js` from a CDN and creates a client with the Project URL and the **anon public key**.

| JS call | SQL it becomes |
|---|---|
| `db.from('patient').select('*')` | `SELECT * FROM patient` |
| `db.from('patient').insert({...})` | `INSERT INTO patient ... VALUES ...` |
| `db.from('patient').update({...}).eq('mr_no', 5)` | `UPDATE patient SET ... WHERE mr_no = 5` |
| `db.from('patient').delete().eq('mr_no', 5)` | `DELETE FROM patient WHERE mr_no = 5` |
| `db.rpc('sp_book_appointment', {...})` | `SELECT sp_book_appointment(...)` |
| `db.from('doctor').select('*, department(dept_name)')` | `doctor JOIN department` (uses the FK) |

**Why functions instead of `CREATE PROCEDURE`?** `supabase.rpc()` can only call PostgreSQL **functions**. So our stored procedures are written as PL/pgSQL functions named `sp_...`. They do exactly what a stored procedure does: run several SQL steps together on the server.

**Why RLS policies (file 03)?** Supabase blocks the anon key with Row Level Security. Operational tables (`patient`, `appointment`, `visit`, `payment`, `schedule`, `doctor`, `department`) allow access for staff/admin operations, while `staff` and `staff_session` are completely locked down from direct `anon` access so only `SECURITY DEFINER` stored procedures (`sp_login`, `sp_validate_session`, `sp_list_staff`, `sp_add_staff`, `sp_delete_staff`) can read or modify staff accounts and password hashes.

## 3. Constraints (01_schema.sql)
| Constraint | Table | Purpose |
|---|---|---|
| PK `SERIAL` | all | auto-numbered unique ID |
| FK `dept_id` | doctor | every doctor belongs to a department |
| FK `doc_id` | schedule | a session belongs to a doctor |
| FK `schedule_id, mr_no, staff_id` | appointment | who booked, for which session, registered by which staff |
| FK + `UNIQUE appt_id` | visit | 1 appointment → at most 1 visit |
| FK + `UNIQUE visit_id` | payment | 1 visit → exactly 1 payment |
| FK `staff_id`, `reversed_by` | payment | staff who collected / reversed (reversal optional) |
| `UNIQUE (schedule_id, slot_no)` | appointment | no two patients in the same slot |
| `UNIQUE username`, `UNIQUE dept_name` | staff, department | no duplicates |
| `UNIQUE uq_single_admin` | staff | partial unique index: at most ONE `admin` in the database |
| `CHECK end_time > start_time` | schedule | valid session time |
| `CHECK >= 0` | age, fee, amount, exp_years | no negative values |

## 4. Triggers
| # | Trigger | When | What it does | Business rule |
|---|---|---|---|---|
| 1 | `trg_schedule_doctor_active` | BEFORE INSERT/UPDATE on schedule | Error if the doctor's status is not `active` | Inactive doctors get no sessions |
| 2 | `trg_appointment_rules` | BEFORE INSERT on appointment | (a) stops the same patient booking the same session twice, (b) counts bookings; if `max_patient` is reached, needs an `override_reason` and marks the booking as an extra (`is_dummy_slot = TRUE`), (c) gives the next `slot_no` automatically | No overbooking without a reason; fair slot numbers |
| 3 | `trg_visit_check` | BEFORE INSERT on visit | Error unless the appointment is `booked` | Cancelled/completed appointments can't get a visit |
| 4 | `trg_visit_complete_appt` | AFTER INSERT on visit | Sets appointment status to `completed` | Status always matches what really happened |
| 5 | `trg_payment_default_amount` | BEFORE INSERT on payment | If no amount is given, takes the doctor's `consultation_fee` through visit → appointment → schedule → doctor | Cashier can't type a wrong fee |
| 6 | `trg_payment_guard` | BEFORE UPDATE on payment | Amount/visit can't be changed; a reversed payment can't be reversed again; `reversed_by` required; sets `reversed_at` | Financial records stay trustworthy (audit) |
| 7 | `trg_staff_single_admin_guard` | BEFORE INSERT/UPDATE/DELETE on staff | Normalizes `role` and `username`; blocks creating a second `admin`, downgrading the admin role, or deleting the single admin account | Exactly one admin exists and cannot be removed |

## 5. Stored procedures
| Procedure | Called from screen | Steps |
|---|---|---|
| `sp_book_appointment(schedule, mr_no, staff, type, override)` | Appointments → Book | INSERT appointment → trigger 2 checks rules → returns new ID |
| `sp_cancel_appointment(appt_id)` | Appointments → Cancel | UPDATE status to `cancelled` only if currently `booked` |
| `sp_record_visit(appt_id, type, diagnosis, prescription, notes, follow_up)` | Visits → Save | INSERT visit → trigger 3 checks, trigger 4 completes the appointment |
| `sp_collect_payment(visit_id, staff, payer_type)` | Payments → Collect | INSERT payment with no amount → trigger 5 fills in the fee |
| `sp_reverse_payment(payment_id, staff)` | Payments → Reverse | UPDATE status to `reversed` → trigger 6 checks and timestamps |
| `sp_login(username, password)` | Login screen | Verifies `pgcrypto` bcrypt hash and creates a session token |
| `sp_validate_session(token)` | App startup | Checks session token is valid and not expired |
| `sp_logout(token)` | Header → Logout | Deletes the session token |
| `sp_list_staff(token)` | Staff (Admin only) | Verifies admin session and returns staff list (without hashes) |
| `sp_add_staff(token, name, role, shift, username, password)` | Staff → Add Staff | Verifies admin session, rejects `admin` role, hashes password, inserts staff |
| `sp_delete_staff(token, target_staff_id)` | Staff → Delete | Verifies admin session and deletes non-admin staff |

## 6. Views
| View | Used on | Shows |
|---|---|---|
| `v_appointment_details` | Dashboard, Appointments, Visits | appointment + patient + doctor + department + session + staff |
| `v_schedule_availability` | Dashboard, Appointments, Schedules | each session with `booked` count and `slots_left` |
| `v_payment_details` | Payments | payment + patient + doctor + collecting/reversing staff |

## 7. Screens and CRUD
| Screen | Actions | CRUD | Main SQL |
|---|---|---|---|
| Dashboard | view today's counts and sessions | R | COUNT patient; SELECT views WHERE session_date = today; SUM payments |
| Patients | add, search, edit, delete | C R U D | INSERT / SELECT ILIKE / UPDATE / DELETE on patient |
| Appointments | book, filter, cancel | C R U | `sp_book_appointment`, `sp_cancel_appointment`, SELECT v_appointment_details |
| Visits | record visit, history | C R | `sp_record_visit`, SELECT visit JOIN appointment/patient/doctor |
| Payments | collect, reverse | C R U | `sp_collect_payment`, `sp_reverse_payment`, SELECT v_payment_details |
| Schedules | add, delete | C R D | INSERT / DELETE schedule, SELECT v_schedule_availability |
| Doctors & Departments | add dept/doctor, activate/deactivate | C R U | INSERT department/doctor, UPDATE doctor.status |
| Staff | list, add, delete non-admin staff (Admin only) | C R D | `sp_list_staff`, `sp_add_staff`, `sp_delete_staff` |

**Navigation:** First sign in on the Login screen (`usman` / `admin123` for Admin; `hamza` / `hamza123` or `fatima` / `fatima123` for Staff). Only the Admin sees and can use the **Staff** tab; all other staff can add/manage patients, appointments, visits, payments, schedules, and doctors/departments. The logged-in user's `staff_id` is saved automatically on appointments and payments.

**Main user journey:** Patients (register) → Appointments (book) → Visits (doctor records) → Payments (cashier collects; reverses if needed).

## 8. Quick tests for the demo video
1. Book 3 patients into a session with `max_patient = 2`. The 3rd fails with "Session is full". Add an override reason and it works as an *extra* slot.
2. Book the same patient twice into the same session. You get an error (trigger 2).
3. Record a visit. The appointment turns `completed` (trigger 4).
4. Collect a payment. The amount equals the doctor's fee (trigger 5).
5. Reverse a payment, then try again. You get "already reversed" (trigger 6).
6. Deactivate a doctor, then add a schedule for them. You get an error (trigger 1).
