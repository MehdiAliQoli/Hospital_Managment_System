# Hospital OPD System – Database & Application Explained

## 1. Folder layout
```
database/
  01_schema.sql                  8 tables + PK, FK, CHECK, UNIQUE
  02_triggers_procedures.sql     8 triggers, 10 stored procedures, 6 views
  03_access_and_sample_data.sql  Supabase permissions + sample data
frontend/
  index.html  login + all screens      style.css  design
  config.js   Supabase connection       app.js     screen logic + all SQL calls
docs/
  01_Requirements_and_Business_Rules.md   erd_v3.dbml   (this file)
```

## 2. Setup
1. Supabase → **SQL Editor** → run `01`, `02`, `03` in order.
2. **Project Settings → API** → copy the Project URL and the anon public key into `frontend/config.js`.
3. Open `frontend/index.html` with VS Code **Live Server**.
4. Log in. The password for every sample account is `pass123`:

| Username | Role |
|---|---|
| `admin` | Admin |
| `reception` | Receptionist |
| `dr.ayesha`, `dr.bilal`, `dr.sara` | Doctor |

## 3. How the frontend connects to PostgreSQL
The page loads `supabase-js` from a CDN. `config.js` calls `supabase.createClient(URL, anonKey)`, which gives the object `db`. Supabase's REST layer (PostgREST) turns each call into SQL:

| JS | SQL |
|---|---|
| `db.from('patient').select('*')` | `SELECT * FROM patient` |
| `.insert({...})` / `.update({...}).eq('mr_no', 5)` / `.delete().eq(...)` | `INSERT` / `UPDATE ... WHERE` / `DELETE ... WHERE` |
| `.eq('status','booked')`, `.ilike('full_name','%ali%')`, `.gte('session_date', d)` | `WHERE` conditions |
| `db.rpc('sp_book_appointment', {...})` | `SELECT sp_book_appointment(...)` |

**Why functions and not `CREATE PROCEDURE`?** `supabase.rpc()` can only call PostgreSQL *functions*, so every stored procedure is a PL/pgSQL function named `sp_...`.

**Login.** `sp_login` compares the typed password with the bcrypt hash (`crypt()` from the pgcrypto extension). It returns the user's ID, name and role, and the frontend shows only that role's tabs. The website can't read the `doctor` and `staff` tables directly because of the password hashes. It reads the `v_doctors` and `v_staff` views instead, which leave the hash out.

**SECURITY DEFINER.** The functions run with the database owner's rights, so they can check passwords and doctor fees on the website's behalf.

**Limitation (state this in your report).** This is a course demo. The anon key, together with the allow-all RLS policies, can still read and write the other tables directly. A production system would use Supabase Auth and give each role its own RLS policies.

## 4. Constraints
| Constraint | Where | Purpose |
|---|---|---|
| PK (SERIAL) | every table | auto ID |
| FK | doctor→department, schedule→doctor, appointment→schedule/patient/staff, visit→appointment, payment→appointment/staff | links rows, blocks orphan records |
| UNIQUE `visit.appt_id`, `payment.appt_id` | visit, payment | at most 1 visit and 1 payment per appointment |
| UNIQUE `(schedule_id, slot_no)` | appointment | no two patients in the same slot |
| UNIQUE `(doc_id, session_date, shift)` | schedule | one session per doctor per shift per day |
| UNIQUE `username` | doctor, staff | unique logins |
| CHECK lists | role, status, shift, booking_type, payer_type, visit_type, marital_status | only valid values |
| CHECK ranges | age 0–130, fee/amount/exp ≥ 0, max_patient > 0, end_time > start_time | valid numbers and times |

## 5. Triggers
| # | Trigger | Event | What it does |
|---|---|---|---|
| T1 | `trg_schedule_doctor_active` | BEFORE INSERT/UPDATE schedule | Blocks a schedule for an inactive doctor |
| T2 | `trg_appointment_rules` | BEFORE INSERT appointment | Marks the booking as DUMMY if the patient is a dummy; blocks past sessions and duplicate real bookings; counts regular + dummy bookings against `max_patient`; when the session is full, a dummy is refused and a real patient needs an override reason (extra); assigns the next slot number |
| T3 | `trg_payment_before_insert` | BEFORE INSERT payment | Allows payment only for a `booked`, non-dummy appointment; sets the amount to the doctor's fee (0 if `free`) |
| T4 | `trg_payment_confirms_appt` | AFTER INSERT payment | Appointment → `confirmed` |
| T5 | `trg_payment_guard` | BEFORE UPDATE payment | Amount and appointment can't change; no double reversal; requires `reversed_by`; sets `reversed_at` |
| T6 | `trg_visit_check` | BEFORE INSERT visit | Allows a visit only when the appointment is `confirmed` (paid) |
| T7 | `trg_visit_complete_appt` | AFTER INSERT visit | Appointment → `completed` |
| T8 | `trg_visit_edit_log` | BEFORE UPDATE visit | Appointment and date can't change; requires `updated_by`; sets `updated_at = now`, `edit_count + 1` |

## 6. Stored procedures
| Procedure | Used by | What it does |
|---|---|---|
| `sp_login(username, password)` | Login screen | Checks the password hash; returns the ID, name and role |
| `sp_create_staff(admin_id, ...)` | Admin → Staff | Checks the caller is an admin and the password has at least 6 characters; hashes the password; inserts the staff account |
| `sp_create_doctor(admin_id, ...)` | Admin → Doctors | Same checks, for a doctor account |
| `sp_set_account_status(admin_id, type, id, status)` | Admin | Activates or deactivates a doctor or staff account (an admin can't deactivate themselves) |
| `sp_book_appointment(schedule, mr_no, staff, type, override)` | Book Appointment | Inserts the appointment; T2 applies the rules |
| `sp_confirm_payment(appt, staff, payer_type)` | Appointments & Payment | Inserts the payment; T3 sets the amount and T4 confirms the appointment |
| `sp_cancel_appointment(appt, staff)` | Appointments & Payment | Only for booked or confirmed appointments; reverses the payment if paid; sets status to cancelled |
| `sp_record_visit(doc_id, appt, ...)` | Doctor → My Appointments | Checks the appointment belongs to this doctor, then inserts the visit (T6 and T7 run) |
| `sp_assign_dummy_slot(appt, mr_no, staff)` | Appointments → Assign Patient | Checks the slot is an open DUMMY and the patient is real and not already booked in that session; puts the patient into the slot with booking type `emergency` |
| `sp_update_visit(doc_id, visit_id, ...)` | Visit popup → Edit | Checks the visit is the doctor's own; updates it (T8 logs who and when) |

## 7. Views
| View | Used for |
|---|---|
| `v_appointment_details` | appointment + patient + doctor + department + session + payment status |
| `v_schedule_availability` | sessions with booked, dummy-reserved and extra counts, and slots left |
| `v_payment_details` | payment + patient + doctor + who confirmed and who reversed |
| `v_visit_details` | visit + patient + doctor + name of the doctor who last edited it (visit popup, history) |
| `v_doctors`, `v_staff` | account lists without the password hash |

## 8. Screens (navigation: tab bar; the tabs shown depend on the role)
| Screen | Role | Actions | CRUD | Main SQL |
|---|---|---|---|---|
| Login | all | log in | R | `sp_login` |
| Dashboard | Admin | today's counts and sessions | R | COUNT patient; SELECT views WHERE date = today; SUM paid payments |
| My Appointments | Doctor | filter by date or all dates, open, view history, add visit | C R | `v_appointment_details WHERE doc_id = me`; `v_visit_details WHERE mr_no`; `sp_record_visit` |
| Patients | Rec., Admin | register, search, edit, delete (admin) | C R U D | INSERT … RETURNING mr_no; SELECT … ILIKE; UPDATE; DELETE |
| Book Appointment | Rec., Admin | search and pick a patient and a session (searchable dropdowns), book or reserve a DUMMY slot, print receipt | C R | `v_schedule_availability`; `sp_book_appointment` |
| Appointments & Payment | Rec., Admin | filter by date/status, receipt, confirm payment, cancel, **assign patient / release a DUMMY slot** (popup) | R U | `v_appointment_details`; `sp_confirm_payment`; `sp_cancel_appointment` |
| Visits | Doctor (own), Admin (all) | search; **View** opens a popup with full details and the edit log; the doctor can **Edit** their own visit | R U | `v_visit_details`; `sp_update_visit` |
| Payments | Rec., Admin | payments for a day | R | `v_payment_details WHERE paid_at` on that day |
| Schedules | Admin | add, delete | C R D | INSERT / DELETE schedule |
| Doctors & Departments | Admin | add department, create doctor, activate/deactivate | C R U | INSERT department; `sp_create_doctor`; `sp_set_account_status` |
| Staff | Admin | create staff, activate/deactivate | C R U | `sp_create_staff`; `sp_set_account_status` |

## 9. Main user journey
**Receptionist:** Patients (register) → Book Appointment (receipt prints) → patient pays → Appointments & Payment → **Confirm Payment**
→ **Doctor:** My Appointments → **Open & Add Visit** → saved, appointment completed.

## 10. Demo-video tests
1. Log in as `dr.ayesha`: Kamran shows "waiting for payment" with no Open button.
2. Log in as `reception`: confirm Kamran's payment. The fee is Rs 2500 automatically.
3. Log in as `dr.ayesha` again: open Kamran, add a visit, and the status becomes completed.
4. Book a patient into the same session again → "already booked" error.
5. Fill a session → "Session is full". Add an override reason → booked as an extra slot.
6. Cancel a confirmed appointment → its payment shows as reversed.
7. As reception, book `EMERGENCY RESERVE` in a session → DUMMY slot. Then **Assign Patient** → the slot shows the real patient with booking type emergency.
8. As a doctor, open a visit → **Edit** → the popup shows "Updated by … on …".
9. As admin, create a doctor, then log in as that doctor. Deactivate them → they can no longer log in.
