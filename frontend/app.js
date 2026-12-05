/* =====================================================================
   app.js  -  Hospital OPD (Doctor / Receptionist / Admin)
   `db` (Supabase client) comes from config.js.
   Every call returns { data, error }; errors from our triggers/procedures
   (e.g. "Session is full") are shown on screen.
   ===================================================================== */

// ---------------- helpers ----------------
const $ = (id) => document.getElementById(id);
const today = () => new Date().toLocaleDateString("en-CA");          // YYYY-MM-DD (local)
const esc = (v) => String(v ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
const time = (t) => (t ? t.slice(0, 5) : "");
const badge = (s) => (s ? `<span class="status ${s}">${s}</span>` : "");
let user = null;    // { user_id, full_name, role }  after login

function showMsg(text, isError = false) {
  const m = $("message");
  m.textContent = text;
  m.className = isError ? "err" : "ok";
  clearTimeout(showMsg.t);
  showMsg.t = setTimeout(() => (m.className = ""), 5000);
}

// run a Supabase call: show error or success text, return data
async function run(promise, okText) {
  const { data, error } = await promise;
  if (error) { showMsg("Error: " + error.message, true); return null; }
  if (okText) showMsg(okText);
  return data ?? true;
}

// columns = [[header, row => html], ...]
function drawTable(id, rows, columns) {
  let html = "<tr>" + columns.map((c) => `<th>${c[0]}</th>`).join("") + "</tr>";
  if (!rows || rows.length === 0) html += `<tr><td colspan="${columns.length}">No records</td></tr>`;
  else rows.forEach((r) => (html += "<tr>" + columns.map((c) => `<td>${c[1](r) ?? ""}</td>`).join("") + "</tr>"));
  $(id).innerHTML = html;
}

function fillSelect(id, rows, valFn, textFn, placeholder) {
  $(id).innerHTML = (placeholder ? `<option value="">${placeholder}</option>` : "") +
    rows.map((r) => `<option value="${valFn(r)}">${esc(textFn(r))}</option>`).join("");
}


/* =====================================================================
   LOGIN / LOGOUT
   sp_login checks the username + hashed password in the database and
   returns the user's id, name and role (admin / receptionist / doctor).
   ===================================================================== */
$("loginForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  $("loginError").textContent = "";
  const btn = $("loginBtn");
  btn.disabled = true;
  btn.textContent = "Signing in...";
  try {
    // SELECT * FROM sp_login(username, password)
    const { data, error } = await db.rpc("sp_login", { p_username: $("l_user").value.trim(), p_password: $("l_pass").value });
    if (error) {
      $("loginError").textContent = error.message.includes("Wrong") ? error.message : "Could not reach database: " + error.message;
      return;
    }
    user = data[0];
    sessionStorage.setItem("opdUser", JSON.stringify(user));   // stay logged in on refresh
    $("loginForm").reset();
    startApp();
  } finally {
    btn.disabled = false;
    btn.textContent = "Sign In";
  }
});

$("logoutBtn").addEventListener("click", () => {
  sessionStorage.removeItem("opdUser");
  history.replaceState(null, "", location.pathname + location.search);
  location.reload();
});

function setMobileNav(open) {
  $("sidebar").classList.toggle("open", open);
  $("navBackdrop").classList.toggle("hidden", !open);
}

$("menuToggle").addEventListener("click", () => setMobileNav(true));
$("navClose").addEventListener("click", () => setMobileNav(false));
$("navBackdrop").addEventListener("click", () => setMobileNav(false));

function startApp() {
  $("loginScreen").classList.add("hidden");
  $("appScreen").classList.remove("hidden");
  $("whoAmI").textContent = `${user.full_name} (${user.role})`;

  // show only the tabs for this role
  const tabs = [...document.querySelectorAll("#nav button")];
  tabs.forEach((b) => b.classList.toggle("hidden", !b.dataset.roles.split(" ").includes(user.role)));

  const requested = location.hash.replace("#", "");
  const allowed = tabs.filter((b) => !b.classList.contains("hidden"));
  const initial = allowed.find((b) => b.dataset.page === requested) || allowed[0];
  if (initial) openPage(initial.dataset.page, false);
}

function openPage(page, pushHash = true) {
  const activeBtn = document.querySelector(`#nav button[data-page="${page}"]`);
  if (!activeBtn || activeBtn.classList.contains("hidden")) return;

  document.querySelectorAll("#nav button").forEach((b) => b.classList.toggle("active", b.dataset.page === page));
  document.querySelectorAll(".page").forEach((p) => p.classList.toggle("active", p.id === page));
  $("pageTitle").textContent = activeBtn.textContent;
  setMobileNav(false);
  window.scrollTo(0, 0);

  if (pushHash && location.hash !== "#" + page) {
    history.pushState(null, "", "#" + page);
  }
  loaders[page]();
}
document.querySelectorAll("#nav button").forEach((b) => b.addEventListener("click", () => openPage(b.dataset.page)));
window.addEventListener("hashchange", () => {
  if (!user) return;
  const page = location.hash.replace("#", "");
  if (page) openPage(page, false);
});


/* =====================================================================
   ADMIN: DASHBOARD
   ===================================================================== */
async function loadDashboard() {
  const p = await db.from("patient").select("*", { count: "exact", head: true });   // SELECT COUNT(*) FROM patient
  $("statPatients").textContent = p.count ?? 0;

  const appts = (await run(db.from("v_appointment_details").select("status").eq("session_date", today()))) || [];
  $("statToday").textContent = appts.filter((a) => a.status !== "cancelled").length;
  $("statUnpaid").textContent = appts.filter((a) => a.status === "booked").length;

  const pays = (await run(db.from("payment").select("amount").eq("status", "paid").gte("paid_at", today()))) || [];
  $("statRevenue").textContent = pays.reduce((s, x) => s + Number(x.amount), 0);

  const sessions = await run(db.from("v_schedule_availability").select("*").eq("session_date", today()).order("start_time"));
  drawTable("tblTodaySessions", sessions, [
    ["Doctor", (r) => esc(r.doctor_name)], ["Department", (r) => esc(r.dept_name)],
    ["Time", (r) => `${time(r.start_time)} - ${time(r.end_time)}`],
    ["Booked", (r) => `${r.booked} / ${r.max_patient}`], ["Slots left", (r) => r.slots_left],
  ]);
}


/* =====================================================================
   DOCTOR: MY APPOINTMENTS  ->  open a paid appointment  ->  add visit
   ===================================================================== */
let doctorAllDates = false;

async function loadMyAppts() {
  if (!$("da_date").value) $("da_date").value = today();
  // SELECT * FROM v_appointment_details WHERE doc_id = me [AND session_date = date] AND status <> 'cancelled'
  let q = db.from("v_appointment_details").select("*").eq("doc_id", user.user_id).neq("status", "cancelled")
    .order("session_date", { ascending: false }).order("slot_no");
  if (!doctorAllDates) q = q.eq("session_date", $("da_date").value);
  const rows = await run(q);
  drawTable("tblMyAppts", rows, [
    ["Date", (r) => r.session_date], ["Slot", (r) => r.slot_no + (r.is_dummy_slot ? " (extra)" : "")],
    ["MR No", (r) => r.mr_no], ["Patient", (r) => esc(r.patient_name)], ["Age", (r) => r.age],
    ["Status", (r) => badge(r.status) + (r.status === "booked" ? " <small>(waiting for payment)</small>" : "")],
    ["", (r) => r.status === "confirmed"
        ? `<button class="small" onclick="openVisit(${r.appointment_id}, ${r.mr_no}, '${esc(r.patient_name)}')">Open &amp; Add Visit</button>`
        : r.status === "completed" ? "✔ Visit done" : ""],
  ]);
}
$("da_date").addEventListener("change", () => { doctorAllDates = false; loadMyAppts(); });
$("da_all").addEventListener("click", () => { doctorAllDates = true; loadMyAppts(); });

async function openVisit(apptId, mrNo, name) {
  $("visitPanel").classList.remove("hidden");
  $("vp_title").textContent = `Visit for ${name} (MR ${mrNo}) - Appointment #${apptId}`;
  $("v_appt").value = apptId;
  // patient's previous visits (any doctor) so the doctor sees history
  const hist = (await run(db.from("v_visit_details").select("*").eq("mr_no", mrNo).order("visit_date", { ascending: false }))) || [];
  $("vp_history").innerHTML = "<b>Previous visits:</b>" + (hist.length ? hist.map((h) =>
    `<div class="history">${h.visit_date} - ${esc(h.doctor_name)}: <b>${esc(h.diagnosis)}</b> | ${esc(h.prescription_text)}</div>`).join("") : " none");
  $("visitPanel").scrollIntoView({ behavior: "smooth" });
}
$("vp_close").addEventListener("click", () => $("visitPanel").classList.add("hidden"));

$("visitForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  // SELECT sp_record_visit(doc_id, appt_id, ...)  -> checks appointment is mine & paid, then completes it
  const id = await run(db.rpc("sp_record_visit", {
    p_doc_id: user.user_id, p_appt_id: parseInt($("v_appt").value), p_visit_type: $("v_type").value,
    p_diagnosis: $("v_diag").value, p_prescription: $("v_presc").value || null,
    p_notes: $("v_notes").value || null, p_follow_up: $("v_follow").value || null,
  }));
  if (id) {
    showMsg("Visit saved (ID " + id + "). Appointment marked completed.");
    $("visitForm").reset(); $("visitPanel").classList.add("hidden"); loadMyAppts();
  }
});


/* =====================================================================
   PATIENTS (receptionist + admin): register, search, edit, delete
   ===================================================================== */
async function loadPatients() {
  const term = $("p_search").value.trim();
  let q = db.from("patient").select("*").order("mr_no", { ascending: false });
  if (term) q = /^\d+$/.test(term)
    ? q.eq("mr_no", term)                                               // WHERE mr_no = term
    : q.or(`full_name.ilike.%${term}%,phone.ilike.%${term}%`);           // WHERE name/phone ILIKE
  const rows = await run(q);
  drawTable("tblPatients", rows, [
    ["MR No", (r) => r.mr_no], ["Name", (r) => esc(r.full_name)], ["Age", (r) => r.age],
    ["Marital", (r) => r.marital_status], ["Guardian", (r) => esc(r.guardian)], ["Phone", (r) => esc(r.phone)],
    ["", (r) => `<button class="small" onclick='editPatient(${JSON.stringify(r).replace(/'/g, "&#39;")})'>Edit</button>` +
        (user.role === "admin" ? `<button class="small danger" onclick="deletePatient(${r.mr_no})">Delete</button>` : "")],
  ]);
}

$("patientForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const row = {
    full_name: $("p_name").value, age: $("p_age").value || null, marital_status: $("p_marital").value || null,
    guardian: $("p_guardian").value || null, phone: $("p_phone").value || null,
  };
  const id = $("p_mr_no").value;
  const res = id
    ? await run(db.from("patient").update(row).eq("mr_no", id), "Patient updated")               // UPDATE
    : await run(db.from("patient").insert(row).select("mr_no").single());                         // INSERT ... RETURNING mr_no
  if (res) {
    if (!id) showMsg("Patient registered. MR No: " + res.mr_no);
    resetPatientForm(); loadPatients();
  }
});

function editPatient(r) {
  $("p_mr_no").value = r.mr_no; $("p_name").value = r.full_name; $("p_age").value = r.age ?? "";
  $("p_marital").value = r.marital_status ?? ""; $("p_guardian").value = r.guardian ?? ""; $("p_phone").value = r.phone ?? "";
  $("p_submit").textContent = "Update Patient"; $("p_cancel").classList.remove("hidden");
}
function resetPatientForm() {
  $("patientForm").reset(); $("p_mr_no").value = "";
  $("p_submit").textContent = "Register Patient"; $("p_cancel").classList.add("hidden");
}
$("p_cancel").addEventListener("click", resetPatientForm);
$("p_search").addEventListener("input", loadPatients);

async function deletePatient(id) {
  if (!confirm("Delete patient " + id + "? (only possible if they have no appointments)")) return;
  if (await run(db.from("patient").delete().eq("mr_no", id), "Patient deleted")) loadPatients();   // DELETE
}


/* =====================================================================
   BOOK APPOINTMENT (receptionist + admin)
   ===================================================================== */
async function loadBook() {
  const patients = (await run(db.from("patient").select("mr_no, full_name, phone").order("full_name"))) || [];
  fillSelect("b_patient", patients, (p) => p.mr_no, (p) => `${p.full_name} (MR ${p.mr_no}, ${p.phone ?? "-"})`, "Select patient");

  const scheds = (await run(db.from("v_schedule_availability").select("*").gte("session_date", today())
    .order("session_date").order("start_time"))) || [];
  fillSelect("b_schedule", scheds, (s) => s.schedule_id,
    (s) => `${s.session_date} ${time(s.start_time)} | ${s.doctor_name} (${s.dept_name}) | ${s.slots_left} left`, "Select doctor session");
}

$("bookForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  // SELECT sp_book_appointment(schedule_id, mr_no, staff_id, type, override_reason)
  const id = await run(db.rpc("sp_book_appointment", {
    p_schedule_id: parseInt($("b_schedule").value), p_mr_no: parseInt($("b_patient").value),
    p_staff_id: user.user_id, p_booking_type: $("b_type").value, p_override_reason: $("b_override").value || null,
  }));
  if (id) {
    showMsg("Appointment #" + id + " booked. Print the receipt and confirm payment.");
    $("bookForm").reset(); loadBook();
    printReceipt(id);
  }
});


/* =====================================================================
   APPOINTMENTS & PAYMENT (receptionist + admin)
   Receipt -> patient pays -> Confirm Payment.  Cancel (refunds if paid).
   ===================================================================== */
async function loadAppointments() {
  if (!$("a_date").value) $("a_date").value = today();
  let q = db.from("v_appointment_details").select("*").eq("session_date", $("a_date").value)
    .order("doctor_name").order("slot_no");
  if ($("a_filter").value) q = q.eq("status", $("a_filter").value);
  const rows = await run(q);
  drawTable("tblAppointments", rows, [
    ["#", (r) => r.appointment_id], ["Patient", (r) => `${esc(r.patient_name)} <small>(MR ${r.mr_no})</small>`],
    ["Doctor", (r) => esc(r.doctor_name)], ["Time", (r) => `${time(r.start_time)}-${time(r.end_time)}`],
    ["Slot", (r) => r.slot_no + (r.is_dummy_slot ? " (extra)" : "")], ["Fee", (r) => "Rs " + r.consultation_fee],
    ["Status", (r) => badge(r.status)], ["Payment", (r) => badge(r.payment_status) || "unpaid"],
    ["Actions", (r) => {
      let b = `<button class="small secondary" onclick="printReceipt(${r.appointment_id})">Receipt</button>`;
      if (r.status === "booked") b += `<button class="small" onclick="confirmPayment(${r.appointment_id})">Confirm Payment</button>`;
      if (r.status === "booked" || r.status === "confirmed")
        b += `<button class="small danger" onclick="cancelAppt(${r.appointment_id}, '${r.status}')">Cancel</button>`;
      return b;
    }],
  ]);
}
["a_date", "a_filter"].forEach((id) => $(id).addEventListener("change", loadAppointments));

async function confirmPayment(apptId) {
  if (!confirm("Has the patient paid the receipt for appointment #" + apptId + "?")) return;
  // SELECT sp_confirm_payment(appt_id, staff_id, payer_type) -> amount = doctor's fee; appointment -> confirmed
  if (await run(db.rpc("sp_confirm_payment", { p_appt_id: apptId, p_staff_id: user.user_id, p_payer_type: $("a_payer").value }),
    "Payment confirmed. Patient can now see the doctor.")) loadAppointments();
}

async function cancelAppt(apptId, status) {
  const note = status === "confirmed" ? " The payment will be reversed (refund)." : "";
  if (!confirm("Cancel appointment #" + apptId + "?" + note)) return;
  // SELECT sp_cancel_appointment(appt_id, staff_id)
  if (await run(db.rpc("sp_cancel_appointment", { p_appt_id: apptId, p_staff_id: user.user_id }), "Appointment cancelled")) loadAppointments();
}

// Opens a small printable receipt (challan) in a new window
async function printReceipt(apptId) {
  const r = await run(db.from("v_appointment_details").select("*").eq("appointment_id", apptId).single());
  if (!r) return;
  const w = window.open("", "_blank", "width=420,height=600");
  w.document.write(`<html><head><title>Receipt #${apptId}</title>
    <style>body{font-family:Arial;padding:20px}h2{margin:0}td{padding:4px 8px}hr{border:1px dashed #999}</style></head><body>
    <h2>Hospital OPD</h2><p>Appointment Receipt</p><hr>
    <table>
      <tr><td>Receipt / Appt #</td><td><b>${apptId}</b></td></tr>
      <tr><td>MR No</td><td>${r.mr_no}</td></tr>
      <tr><td>Patient</td><td>${esc(r.patient_name)}</td></tr>
      <tr><td>Doctor</td><td>${esc(r.doctor_name)} (${esc(r.dept_name)})</td></tr>
      <tr><td>Date / Time</td><td>${r.session_date} ${time(r.start_time)}</td></tr>
      <tr><td>Slot No</td><td>${r.slot_no}</td></tr>
      <tr><td>Fee</td><td><b>Rs ${r.payment_status === "paid" ? r.amount : r.consultation_fee}</b></td></tr>
      <tr><td>Payment</td><td>${r.payment_status === "paid" ? "PAID" : "UNPAID - pay at counter"}</td></tr>
      <tr><td>Issued by</td><td>${esc(user.full_name)}</td></tr>
    </table><hr><small>${new Date().toLocaleString()}</small>
    <script>window.print()<\/script></body></html>`);
  w.document.close();
}


/* =====================================================================
   VISITS (doctor: own visits, admin: all visits)
   ===================================================================== */
async function loadVisits() {
  let q = db.from("v_visit_details").select("*").order("visit_date", { ascending: false });
  if (user.role === "doctor") q = q.eq("doc_id", user.user_id);       // doctor sees only his own
  const term = $("vs_search").value.trim();
  if (term) q = q.ilike("patient_name", `%${term}%`);
  const rows = await run(q);
  drawTable("tblVisits", rows, [
    ["Date", (r) => r.visit_date], ["Patient", (r) => `${esc(r.patient_name)} <small>(MR ${r.mr_no})</small>`],
    ["Doctor", (r) => esc(r.doctor_name)], ["Type", (r) => r.visit_type], ["Diagnosis", (r) => esc(r.diagnosis)],
    ["Prescription", (r) => esc(r.prescription_text)], ["Notes", (r) => esc(r.report_notes)], ["Follow up", (r) => r.follow_up_by],
  ]);
}
$("vs_search").addEventListener("input", loadVisits);


/* =====================================================================
   PAYMENTS (receptionist + admin)
   ===================================================================== */
async function loadPayments() {
  if (!$("pay_date").value) $("pay_date").value = today();
  const d = $("pay_date").value;
  // paid_at between start and end of the chosen day
  const next = new Date(d); next.setDate(next.getDate() + 1);
  const rows = await run(db.from("v_payment_details").select("*")
    .gte("paid_at", d).lt("paid_at", next.toISOString().slice(0, 10)).order("payment_id", { ascending: false }));
  drawTable("tblPayments", rows, [
    ["ID", (r) => r.payment_id], ["Appt", (r) => r.appt_id], ["Patient", (r) => esc(r.patient_name)],
    ["Doctor", (r) => esc(r.doctor_name)], ["Amount", (r) => "Rs " + r.amount], ["Payer", (r) => r.payer_type],
    ["Status", (r) => badge(r.status)], ["Confirmed by", (r) => esc(r.confirmed_by)],
    ["Time", (r) => new Date(r.paid_at).toLocaleTimeString()], ["Reversed by", (r) => esc(r.reversed_by_name)],
  ]);
}
$("pay_date").addEventListener("change", loadPayments);


/* =====================================================================
   ADMIN: SCHEDULES
   ===================================================================== */
async function loadSchedules() {
  const docs = (await run(db.from("v_doctors").select("doc_id, full_name").eq("status", "active").order("full_name"))) || [];
  fillSelect("s_doctor", docs, (d) => d.doc_id, (d) => d.full_name, "Select doctor");
  const rows = await run(db.from("v_schedule_availability").select("*").order("session_date", { ascending: false }));
  drawTable("tblSchedules", rows, [
    ["ID", (r) => r.schedule_id], ["Doctor", (r) => esc(r.doctor_name)], ["Date", (r) => r.session_date],
    ["Shift", (r) => r.shift], ["Time", (r) => `${time(r.start_time)} - ${time(r.end_time)}`],
    ["Booked", (r) => `${r.booked} / ${r.max_patient}`],
    ["", (r) => `<button class="small danger" onclick="deleteSchedule(${r.schedule_id})">Delete</button>`],
  ]);
}

$("schedForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const ok = await run(db.from("schedule").insert({                       // INSERT INTO schedule
    doc_id: parseInt($("s_doctor").value), session_date: $("s_date").value, shift: $("s_shift").value,
    start_time: $("s_start").value, end_time: $("s_end").value, max_patient: parseInt($("s_max").value),
  }), "Schedule added");
  if (ok) { $("schedForm").reset(); loadSchedules(); }
});

async function deleteSchedule(id) {
  if (!confirm("Delete schedule " + id + "? (only if it has no appointments)")) return;
  if (await run(db.from("schedule").delete().eq("schedule_id", id), "Schedule deleted")) loadSchedules();
}


/* =====================================================================
   ADMIN: DEPARTMENTS + DOCTOR ACCOUNTS
   ===================================================================== */
async function loadDoctors() {
  const depts = (await run(db.from("department").select("*").order("dept_name"))) || [];
  fillSelect("doc_dept", depts, (d) => d.dept_id, (d) => d.dept_name, "Select department");
  drawTable("tblDepartments", depts, [["ID", (r) => r.dept_id], ["Department", (r) => esc(r.dept_name)]]);

  const docs = await run(db.from("v_doctors").select("*").order("doc_id"));   // view hides password_hash
  drawTable("tblDoctors", docs, [
    ["ID", (r) => r.doc_id], ["Name", (r) => esc(r.full_name)], ["Qualification", (r) => esc(r.qualification)],
    ["Exp", (r) => r.exp_years], ["Fee", (r) => "Rs " + r.consultation_fee], ["Department", (r) => esc(r.dept_name)],
    ["Username", (r) => esc(r.username)], ["Status", (r) => badge(r.status)],
    ["", (r) => `<button class="small" onclick="setStatus('doctor', ${r.doc_id}, '${r.status}')">${r.status === "active" ? "Deactivate" : "Activate"}</button>`],
  ]);
}

$("deptForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  if (await run(db.from("department").insert({ dept_name: $("d_name").value }), "Department added")) { $("deptForm").reset(); loadDoctors(); }
});

$("docForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  // SELECT sp_create_doctor(admin_id, ...)  -> password stored as a bcrypt hash
  const id = await run(db.rpc("sp_create_doctor", {
    p_admin_id: user.user_id, p_name: $("doc_name").value, p_qual: $("doc_qual").value || null,
    p_exp: $("doc_exp").value ? parseInt($("doc_exp").value) : null, p_fee: Number($("doc_fee").value),
    p_dept_id: parseInt($("doc_dept").value), p_username: $("doc_user").value.trim(), p_password: $("doc_pass").value,
  }));
  if (id) { showMsg("Doctor account created (ID " + id + ")"); $("docForm").reset(); loadDoctors(); }
});

async function setStatus(type, id, current) {
  const newStatus = current === "active" ? "inactive" : "active";
  // SELECT sp_set_account_status(admin_id, type, id, status)
  if (await run(db.rpc("sp_set_account_status", { p_admin_id: user.user_id, p_type: type, p_id: id, p_status: newStatus }),
    "Account " + newStatus)) type === "doctor" ? loadDoctors() : loadStaff();
}


/* =====================================================================
   ADMIN: STAFF ACCOUNTS
   ===================================================================== */
async function loadStaff() {
  const rows = await run(db.from("v_staff").select("*").order("staff_id"));
  drawTable("tblStaff", rows, [
    ["ID", (r) => r.staff_id], ["Name", (r) => esc(r.full_name)], ["Role", (r) => r.role], ["Shift", (r) => r.shift],
    ["Username", (r) => esc(r.username)], ["Status", (r) => badge(r.status)],
    ["", (r) => r.staff_id === user.user_id ? "(you)" :
        `<button class="small" onclick="setStatus('staff', ${r.staff_id}, '${r.status}')">${r.status === "active" ? "Deactivate" : "Activate"}</button>`],
  ]);
}

$("staffForm").addEventListener("submit", async (e) => {
  e.preventDefault();
  const id = await run(db.rpc("sp_create_staff", {
    p_admin_id: user.user_id, p_name: $("st_name").value, p_role: $("st_role").value,
    p_shift: $("st_shift").value, p_username: $("st_user").value.trim(), p_password: $("st_pass").value,
  }));
  if (id) { showMsg("Staff account created (ID " + id + ")"); $("staffForm").reset(); loadStaff(); }
});


/* =====================================================================
   START
   ===================================================================== */
const loaders = {
  dashboard: loadDashboard, myAppts: loadMyAppts, patients: loadPatients, book: loadBook,
  appointments: loadAppointments, visits: loadVisits, payments: loadPayments,
  schedules: loadSchedules, doctors: loadDoctors, staff: loadStaff,
};

// already logged in (page refresh)?
const saved = sessionStorage.getItem("opdUser");
if (saved) { user = JSON.parse(saved); startApp(); }
