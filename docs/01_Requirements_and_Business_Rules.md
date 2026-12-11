# Hospital OPD System – Requirements, Business Rules & ERD Changes

## 1. Your points (in English)

The system has **three interfaces**: Doctor, Receptionist (Staff), and Admin.

**Doctor**
- After logging in, the doctor sees **all of their own bookings** (appointments), by date or all dates.
- The doctor opens a booking and **adds a visit** (diagnosis, prescription, notes, follow-up date).
- When the visit is saved, it is recorded in the database against that patient, and the appointment is marked as done.

**Receptionist (Staff)**
- Registers (adds) patients.
- Books an appointment for a patient with a doctor.
- After booking, **prints a receipt (challan)**. The patient pays at the counter. The receptionist then presses **Confirm Payment** and the payment is recorded.
- Example: a walk-in patient arrives → registered → appointment booked with a doctor → receipt printed → patient pays → receptionist confirms payment.
- Can **cancel a booking**.

**New requests (v3)**
- When adding a patient, the receptionist can mark them as a **dummy patient**. A dummy patient is booked into specific slots to **reserve them for emergencies**, so normal bookings can't fill the session to its maximum. These bookings show a **DUMMY** label. When an emergency patient arrives, the reserved slot is given to them.
- On Book Appointment, the **patient** and **doctor** dropdowns also have a **search box**.
- A doctor can **edit an old visit** (for example after saving by mistake). Every edit is **logged**: updated by, date/time, and number of edits.
- In the visit list, the doctor clicks **View** to open a **popup window** with the full visit details, instead of reading long table rows.

**Admin**
- Has access to **everything**.
- Creates new **doctor accounts**, **staff accounts**, and **patients**.
- Can view all visits, payments, appointments and schedules.

---

## 2. Business rules (updated)

**Users and access**
1. There are three user roles: **Admin**, **Receptionist** and **Doctor**.
2. There is only **one Admin** in the system (`uq_single_admin` + `trg_staff_single_admin_guard`), and that Admin account cannot be deleted or deactivated. Only the Admin can create doctor and non-admin staff accounts. Nobody can sign themselves up.
3. Every account has a unique username and a password. Passwords are stored only as hashes.
4. The Admin can deactivate an account. A deactivated user cannot log in, and an inactive doctor cannot be given new schedules.
5. Patients do not log in. They are registered by the Receptionist or the Admin and are identified by an **MR number**.

**Departments, doctors and schedules**
6. Every doctor belongs to exactly one department and has a fixed consultation fee.
7. The Admin creates doctor sessions (schedules): date, shift (morning/evening), start and end time, and the maximum number of patients.
8. A doctor can have only one session per shift per day.

**Appointments**
9. Only the Receptionist or the Admin can book an appointment, and the system records who booked it.
10. A patient cannot be booked twice in the same session, and sessions in the past cannot be booked.
11. Slot numbers are given automatically, in order.
12. When a session is full (it has reached `max_patient`), it can only take an extra patient if an **override reason** is entered. That booking is marked as an **extra** patient (not the same as a dummy slot).
13. Appointment status flow: **booked** (unpaid) → **confirmed** (paid) → **completed** (visit done). A booked or confirmed appointment can be **cancelled**.

**Dummy (emergency reserve) slots**
14. A patient can be registered as a **dummy patient** (`is_dummy = TRUE`). A dummy patient is a placeholder, not a real person.
15. Booking a dummy patient **reserves a slot** for emergencies. It is shown as DUMMY and counts towards `max_patient`.
16. A dummy slot cannot be paid for or visited. When an emergency patient arrives, staff **assign the real patient** to that slot, keeping the slot number. Its booking type becomes `emergency`, and it then follows the normal flow (receipt → payment → visit).
17. An unused dummy slot can be **released** (cancelled), which frees the slot for normal bookings.
18. The same dummy patient can reserve several slots in one session. If a session is already full, no dummy slot can be added.
- **Deletion:** An Admin can delete a dummy patient and its dummy reservations. A dummy patient with a non-dummy appointment, payment, or visit history cannot be deleted.

**Payment**
19. After booking, a receipt is printed. The patient pays at reception **before seeing the doctor**.
20. The Receptionist confirms the payment. The amount is always the doctor's consultation fee (0 if marked *free*), and staff cannot type a different amount.
21. Each appointment has at most one payment.
22. A payment can never be edited. If a paid appointment is cancelled, its payment is **reversed** (refunded), and the system records who reversed it and when. A payment cannot be reversed twice.

**Visits**
23. A doctor can add a visit only for **their own** appointment, and only after payment is confirmed.
24. Each appointment has at most one visit. Saving the visit marks the appointment **completed**.
25. Before adding a visit, the doctor can see the patient's previous visits.
26. A doctor can **edit only their own visits**. The appointment and visit date cannot change.
27. Every edit is logged in the visit: `updated_by` (doctor), `updated_at` (date and time) and `edit_count`. The popup shows "Updated by … on …".

---

## 3. Use cases per role

| Role | Main tasks |
|---|---|
| Receptionist | Register / search / edit patients (incl. dummy) · Reserve DUMMY slots · Assign emergency patient to a DUMMY slot · Book appointment · Print receipt · Confirm payment · Cancel appointment · View today's payments |
| Doctor | View own appointments (by date / all) · Open a paid appointment · View the patient's past visits · Add visit · View a visit in a popup · Edit own visit (logged) |
| Admin | Everything the receptionist can do · Dashboard · Create, activate and deactivate doctor and staff accounts · Add departments · Create and delete schedules · View all visits and payments · Delete dummy patients |

---

## 4. Changes to your ERD

| # | Change | Why |
|---|---|---|
| 1 | **PAYMENT is now linked to APPOINTMENT** (`payment.appt_id`, 1 : 0..1), not to VISIT. The "billed by" line moves from VISIT to APPOINTMENT ("paid for") | The patient pays at reception **before** the visit. In the old design, a payment could only exist after the doctor's visit. |
| 2 | **DOCTOR gets `username` and `password_hash`** | Doctors need to log in to their own interface. |
| 3 | **STAFF gets `password_hash` and `status`**; `role` is limited to `receptionist` / `admin` | Login, and the Admin can deactivate staff. |
| 4 | **APPOINTMENT.status** values: `booked`, `confirmed`, `completed`, `cancelled` | Shows whether the appointment is unpaid, paid, visited or cancelled. |
| 5 | **SCHEDULE**: unique (`doc_id`, `session_date`, `shift`) | A doctor can't have two sessions in the same shift on the same day. |
| 6 | **PATIENT** gets `created_at` | Records when the patient was registered. |
| 7 | **PATIENT** gets `is_dummy` | Marks placeholder patients used to reserve emergency slots. |
| 8 | **VISIT** gets `updated_at`, `updated_by` (FK → DOCTOR), `edit_count` | Edit log for visits. |
| 9 | **APPOINTMENT.booking_type** adds `emergency`; `is_dummy_slot` now means "reserved dummy slot", and an extra patient beyond the limit is marked by `override_reason` | Supports dummy / emergency slots. |

Everything else (entities, PKs and the other relationships) stays the same, and there are still **8 entities**.

**Updated relationships:**
- PATIENT 1 —— 0..* APPOINTMENT (books)
- SCHEDULE 1 —— 0..* APPOINTMENT (holds)
- DOCTOR 1 —— 0..* SCHEDULE (works)
- DEPARTMENT 1 —— 1..* DOCTOR (has)
- STAFF 1 —— 0..* APPOINTMENT (registers)
- APPOINTMENT 1 —— 0..1 VISIT (is fulfilled by)
- **APPOINTMENT 1 —— 0..1 PAYMENT (paid by)** ← changed
- STAFF 1 —— 0..* PAYMENT (collects / confirms)
- STAFF 0..1 —— 0..* PAYMENT (reverses)
- **DOCTOR 0..1 —— 0..* VISIT (updates)** ← new (edit log)

`erd_v3.dbml` has the updated schema. Paste it into dbdiagram.io (or copy the tables into DB Designer) to redraw the ERD.
