// SportHop moderator site. Sign-in: email code, then a TOTP second factor (enrolled on first visit).
// Everything goes through the API's /v1/admin/... routes, which check the staff role and the
// second factor again and audit each read and decision. Member content is only ever set as text.
import { createClient } from "https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.49.1/+esm";
import { config } from "./config.js";

const supabase = createClient(config.supabaseUrl, config.anonKey, {
  // Per tab: closing the tab ends the moderator session. The sign-in link from the email opens a
  // new tab and brings the session in its URL (implicit flow, so no state is needed from this tab).
  auth: { storage: window.sessionStorage, persistSession: true, autoRefreshToken: true, detectSessionInUrl: true, flowType: "implicit" },
});
const view = document.getElementById("view");
let me = null;

// DOM ------------------------------------------------------------------------------------------

function h(tag, attrs = {}, ...children) {
  const node = document.createElement(tag);
  for (const [key, value] of Object.entries(attrs)) {
    if (value === undefined || value === null || value === false) continue;
    if (key.startsWith("on")) node.addEventListener(key.slice(2), value);
    else if (key === "class") node.className = value;
    else node.setAttribute(key, value === true ? "" : value);
  }
  for (const child of children.flat()) {
    if (child === null || child === undefined || child === false) continue;
    node.append(child instanceof Node ? child : document.createTextNode(String(child)));
  }
  return node;
}
const show = (...nodes) => view.replaceChildren(...nodes);
const badge = (value, extra) => h("span", { class: `badge ${extra ?? value ?? ""}` }, String(value ?? "—").replaceAll("_", " "));
const time = (value) => (value ? new Date(value).toLocaleString() : "—");
const card = (title, ...body) => h("section", { class: "card" }, title ? h("h3", {}, title) : null, ...body);
const details = (pairs) => h("dl", {}, pairs.flatMap(([k, v]) => [h("dt", {}, k), h("dd", {}, v ?? "—")]));
const userLink = (id, name) => (id ? h("a", { href: `#/users/${id}` }, name || id) : "—");
const eventLink = (id, title) => (id ? h("a", { href: `#/events/${id}` }, title || id) : "—");
// A reported message comes as its whole text; the lists show the start of it.
const short = (text) => (text && text.length > 80 ? text.slice(0, 80) + "…" : text);
const failure = (error) => card(null, h("p", { class: "error" }, error.message));

function table(headers, rows, onClick) {
  if (!rows.length) return h("p", { class: "muted" }, "Nothing here.");
  return h("table", {},
    h("thead", {}, h("tr", {}, headers.map((x) => h("th", {}, x)))),
    h("tbody", {}, rows.map(([cells, target]) =>
      h("tr", { class: onClick && target ? "row" : null, onclick: onClick && target ? () => onClick(target) : null },
        cells.map((c) => h("td", {}, c ?? "—"))))));
}

// Asks for the reason (or note) before a decision. Resolves with the text, or null when cancelled.
function decide({ title, hint = "", label = "Reason (kept in the decision log, never shown to members)", optional = false, run }) {
  const dialog = document.getElementById("decide");
  const reason = document.getElementById("decide-reason");
  const error = document.getElementById("decide-error");
  const ok = document.getElementById("decide-ok");
  document.getElementById("decide-title").textContent = title;
  document.getElementById("decide-hint").textContent = hint;
  document.getElementById("decide-label").textContent = label;
  reason.value = "";
  error.textContent = "";
  return new Promise((resolve) => {
    const confirm = async (event) => {
      event.preventDefault();
      const text = reason.value.trim();
      if (!text && !optional) { error.textContent = "Required."; return; }
      ok.disabled = true;
      try {
        await run(text);
        dialog.close();
        resolve(true);
      } catch (e) {
        error.textContent = e.message;
      } finally {
        ok.disabled = false;
      }
    };
    ok.onclick = confirm;
    dialog.onclose = () => resolve(false);
    dialog.showModal();
    reason.focus();
  });
}

// API ------------------------------------------------------------------------------------------

class ApiError extends Error {
  constructor(status, code, message) { super(message); this.status = status; this.code = code; }
}

async function api(method, path, body) {
  const { data } = await supabase.auth.getSession();
  if (!data.session) throw new ApiError(401, "UNAUTHENTICATED", "Signed out");
  const response = await fetch(`${config.apiBase}/v1/admin${path}`, {
    method,
    headers: { Authorization: `Bearer ${data.session.access_token}`, ...(body ? { "Content-Type": "application/json" } : {}) },
    body: body ? JSON.stringify(body) : undefined,
  });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok) {
    const error = new ApiError(response.status, payload.error?.code, payload.error?.message ?? `HTTP ${response.status}`);
    if (error.status === 401 || error.code === "MFA_REQUIRED") start();
    throw error;
  }
  return payload.data;
}

const decision = (path, extra = {}) => (reason) => api(path.method ?? "POST", path.url ?? path, { ...extra, reason });

async function photo(id, caption) {
  const img = h("img", { alt: caption ?? "Photo" });
  api("GET", `/photos/${id}`).then((p) => { img.src = p.url; }).catch(() => { img.alt = "Could not load"; });
  return h("figure", {}, img, caption ? h("figcaption", { class: "muted" }, caption) : null);
}

// Sign-in --------------------------------------------------------------------------------------

async function start() {
  me = null;
  document.getElementById("nav").hidden = true;
  document.getElementById("who").textContent = "";
  const { data } = await supabase.auth.getSession();
  document.getElementById("signout").hidden = !data.session;
  if (!data.session) return signIn();
  const { data: level } = await supabase.auth.mfa.getAuthenticatorAssuranceLevel();
  if (level?.currentLevel !== "aal2") return secondFactor();
  try {
    me = await api("GET", "/me");
  } catch (e) {
    if (e.code === "FORBIDDEN") {
      return show(h("div", { class: "card narrow" }, h("h3", {}, "Not a moderator"),
        h("p", {}, "This account has no moderator role. Roles are granted by an operator.")));
    }
    return show(failure(e));
  }
  document.getElementById("nav").hidden = false;
  showWho();
  route();
}

function showWho() {
  document.getElementById("who").textContent =
    `${me.display_name ?? "Moderator"} · ${me.role} · ${me.open_reports} open · ${me.pending_photos} photos to review`;
}

function signIn() {
  const email = h("input", { type: "email", autocomplete: "email", required: true });
  const code = h("input", { inputmode: "numeric", autocomplete: "one-time-code", maxlength: 6 });
  const error = h("p", { class: "error" });
  const codeStep = h("div", { hidden: true },
    h("p", {}, "Check your email. Open the sign-in link in this browser, or enter the code if the email has one."),
    h("label", {}, "Code from the email", code),
    h("div", { class: "actions" }, h("button", { class: "primary", onclick: verify }, "Sign in")));
  async function send() {
    error.textContent = "";
    // Existing accounts only: the site never creates one. Without custom SMTP the email has a
    // link instead of a code; the link comes back to this site (it must be in the Redirect URLs).
    const { error: e } = await supabase.auth.signInWithOtp({ email: email.value.trim(),
      options: { shouldCreateUser: false, emailRedirectTo: `${location.origin}/` } });
    if (e) { error.textContent = e.message; return; }
    codeStep.hidden = false;
    code.focus();
  }
  async function verify() {
    error.textContent = "";
    const { error: e } = await supabase.auth.verifyOtp({ email: email.value.trim(), token: code.value.trim(), type: "email" });
    if (e) { error.textContent = e.message; return; }
    start();
  }
  show(h("div", { class: "card narrow" }, h("h3", {}, "Sign in"),
    h("label", {}, "Email of your SportHop account", email),
    h("div", { class: "actions" }, h("button", { onclick: send }, "Send code")),
    codeStep, error));
}

async function secondFactor() {
  const { data, error: listError } = await supabase.auth.mfa.listFactors();
  if (listError) return show(failure(listError));
  const verified = data.totp.find((f) => f.status === "verified");
  const code = h("input", { inputmode: "numeric", autocomplete: "one-time-code", maxlength: 6 });
  const error = h("p", { class: "error" });
  let factorId = verified?.id;
  let setup = null;
  if (!verified) {
    // Leftovers from an unfinished setup would block a new one.
    for (const f of data.all.filter((f) => f.factor_type === "totp" && f.status !== "verified")) {
      await supabase.auth.mfa.unenroll({ factorId: f.id });
    }
    const { data: enrolled, error: e } = await supabase.auth.mfa.enroll({ factorType: "totp", friendlyName: "SportHop moderation" });
    if (e) return show(failure(e));
    factorId = enrolled.id;
    setup = [
      h("p", {}, "Scan this with an authenticator app (Google Authenticator, 1Password, …), then enter the 6-digit code."),
      h("img", { class: "qr", src: enrolled.totp.qr_code, alt: "QR code" }),
      h("p", { class: "muted" }, "Or enter the key: ", h("code", {}, enrolled.totp.secret)),
    ];
  }
  async function verify() {
    error.textContent = "";
    const { error: e } = await supabase.auth.mfa.challengeAndVerify({ factorId, code: code.value.trim() });
    if (e) { error.textContent = e.message; return; }
    start();
  }
  show(h("div", { class: "card narrow" }, h("h3", {}, verified ? "Two-factor code" : "Set up two-factor sign-in"),
    setup, h("label", {}, "Code from your authenticator app", code),
    h("div", { class: "actions" }, h("button", { class: "primary", onclick: verify }, "Continue")), error));
  code.focus();
}

document.getElementById("signout").onclick = async () => {
  await supabase.auth.signOut();
  location.hash = "";
  start();
};

// Pages ----------------------------------------------------------------------------------------

async function route() {
  if (!me) return;
  const [path, query] = location.hash.replace(/^#/, "").split("?");
  const params = new URLSearchParams(query ?? "");
  const parts = path.split("/").filter(Boolean);
  for (const a of document.querySelectorAll("#nav a")) {
    a.classList.toggle("on", (a.getAttribute("href").slice(2).split("/")[0] || "reports") === (parts[0] || "reports"));
  }
  show(h("p", { class: "muted" }, "Loading…"));
  // The open-case count changes with every decision.
  api("GET", "/me").then((fresh) => { me = fresh; showWho(); }).catch(() => {});
  try {
    if (!parts.length || parts[0] === "reports" && !parts[1]) return await queuePage(params.get("state") ?? "active");
    if (parts[0] === "reports") return await reportPage(parts[1]);
    if (parts[0] === "photos") return await photosPage(params.get("state") ?? "pending");
    if (parts[0] === "users" && parts[1]) return await userPage(parts[1]);
    if (parts[0] === "users") return await usersPage(params.get("q") ?? "");
    if (parts[0] === "events") return await eventPage(parts[1]);
    if (parts[0] === "actions") return await actionsPage();
    if (parts[0] === "metrics") return await metricsPage(params.get("days") ?? "30");
    show(card(null, "Page not found."));
  } catch (e) {
    if (e.status !== 401 && e.code !== "MFA_REQUIRED") show(failure(e));
  }
}
window.addEventListener("hashchange", route);
const reload = () => route();

async function queuePage(state) {
  const reports = await api("GET", `/reports?state=${encodeURIComponent(state)}`);
  const tabs = [["active", "Active"], ["open", "New"], ["in_review", "In review"], ["closed", "Closed"]];
  show(h("h2", {}, "Reports"),
    h("div", { class: "tabs" }, tabs.map(([key, label]) =>
      h("a", { href: `#/reports?state=${key}`, class: key === state ? "on" : null }, label))),
    card(null, table(["", "Target", "What", "Reason", "Reporter", "Reports on target", "Sent", "State"],
      reports.map((r) => [[
        r.urgent && r.state !== "closed" ? badge("urgent") : "",
        r.target_type, short(r.label) ?? "—", r.reason.replaceAll("_", " "), r.reporter?.display_name ?? "deleted member",
        r.open_reports_on_target, time(r.created_at), badge(r.state),
      ], r.id]), (id) => { location.hash = `#/reports/${id}`; })));
}

async function reportPage(id) {
  const r = await api("GET", `/reports/${id}`);
  const t = r.target;
  const withCase = (path, extra) => decision(path, { ...extra, report_id: r.id });
  const act = (label, title, path, opts = {}) => h("button", { class: opts.danger ? "danger" : null,
    onclick: async () => { if (await decide({ title, hint: opts.hint, run: withCase(path) })) reload(); } }, label);

  let evidence, targetNow, buttons = [];
  if (r.target_type === "user") {
    evidence = [details([["Name", r.evidence.display_name], ["About", r.evidence.about]]),
      h("div", { class: "photos" }, await Promise.all((r.evidence.photo_ids ?? []).map((p) => photo(p))))];
    targetNow = t ? details([["Member", userLink(t.id, t.display_name)], ["Account", badge(t.account_state)]]) : "Account no longer exists.";
    if (t?.account_state === "suspended") buttons.push(act("Reactivate member", "Reactivate this member?", `/users/${t.id}/reactivate`));
    else if (t) buttons.push(act("Suspend member", "Suspend this member?", `/users/${t.id}/suspend`, { danger: true,
      hint: "They leave their upcoming events, the events they host are cancelled, their profile is hidden." }));
  } else if (r.target_type === "event") {
    evidence = details([["Title", r.evidence.title], ["Description", h("blockquote", {}, r.evidence.description ?? "")],
      ["Starts", time(r.evidence.start_at)], ["Status then", r.evidence.status], ["Host", userLink(r.evidence.host_id)]]);
    targetNow = t ? details([["Event", eventLink(t.id, t.title)], ["Status", badge(t.status)], ["Visibility", badge(t.visibility)]])
      : "Event no longer exists.";
    if (t) buttons.push(t.visibility === "hidden"
      ? act("Show event", "Show this event again?", `/events/${t.id}/unhide`)
      : act("Hide event", "Hide this event?", `/events/${t.id}/hide`, { danger: true, hint: "It leaves Discover, joins and chat stop; the host still sees it." }));
    if (t?.status === "published") buttons.push(act("Cancel event", "Cancel this event?", `/events/${t.id}/cancel`, { danger: true,
      hint: "Participants are notified: “Cancelled by SportHop moderators”." }));
  } else if (r.target_type === "message") {
    evidence = [h("blockquote", {}, r.evidence.body ?? ""),
      details([["Author", userLink(r.evidence.author_id, t?.author_name)], ["Event", eventLink(r.evidence.event_id)], ["Sent", time(r.evidence.created_at)]])];
    targetNow = t ? details([["Message", t.removed ? badge("removed", "hidden") : "still visible in the chat"]]) : "Message no longer exists.";
    if (t && !t.removed) buttons.push(act("Remove message", "Remove this message?", `/messages/${t.id}/remove`, { danger: true,
      hint: "Members see “message removed”." }));
  } else {
    evidence = [h("div", { class: "photos" }, await photo(r.target_id, `slot ${r.evidence.slot}`)),
      details([["Owner", userLink(r.evidence.owner_id)]])];
    targetNow = t ? details([["Review", badge(t.review_status)], ["Owner", userLink(t.owner_id)]]) : "Photo no longer exists.";
    if (t) buttons.push(...reviewButtons(t, { report_id: r.id }));
  }

  const caseButtons = [
    h("button", { onclick: async () => { if (await decide({ title: "Add a note", label: "Note", run: (note) => api("POST", `/reports/${r.id}/note`, { note }) })) reload(); } }, "Add note"),
    r.state === "closed"
      ? h("button", { onclick: async () => { if (await decide({ title: "Reopen this case?", label: "Note (optional)", optional: true, run: (note) => api("POST", `/reports/${r.id}/reopen`, { note }) })) reload(); } }, "Reopen")
      : h("button", { class: "primary", onclick: async () => { if (await decide({ title: "Close this case?", hint: "The reporter sees it as closed.", label: "Outcome note (optional)", optional: true, run: (note) => api("POST", `/reports/${r.id}/close`, { note }) })) reload(); } }, "Close case"),
  ];

  show(h("h2", {}, "Report ", badge(r.state), " ", r.urgent ? badge("urgent") : ""),
    h("div", { class: "grid" },
      card("Case", details([["Target", r.target_type], ["Reason", r.reason.replaceAll("_", " ")],
        ["Explanation", r.explanation ? h("blockquote", {}, r.explanation) : "—"],
        ["Reporter", userLink(r.reporter?.id, r.reporter?.display_name ?? "deleted member")], ["Sent", time(r.created_at)]]),
        h("div", { class: "actions" }, caseButtons)),
      card("Now", targetNow, h("div", { class: "actions" }, buttons))),
    card("What the reporter saw", evidence),
    card("Other reports on this target", table(["Reason", "State", "Sent"],
      r.other_reports.map((x) => [[x.reason.replaceAll("_", " "), badge(x.state), time(x.created_at)], x.id]),
      (rid) => { location.hash = `#/reports/${rid}`; })),
    card("History", actionsTable(r.actions)));
}

// Approve needs no reason; reject does (the member only sees "not approved").
function reviewButtons(p, extra = {}) {
  const buttons = [];
  if (p.review_status !== "approved") {
    buttons.push(h("button", { class: "primary", onclick: async () => {
      if (await decide({ title: "Approve this photo?", hint: "Other members will see it.", label: "Note (optional)", optional: true,
        run: decision(`/photos/${p.id}/approve`, extra) })) reload();
    } }, "Approve"));
  }
  if (p.review_status !== "rejected") {
    buttons.push(h("button", { class: "danger", onclick: async () => {
      if (await decide({ title: "Reject this photo?", hint: "It is hidden from others; the member sees “not approved” and can upload another.",
        run: decision(`/photos/${p.id}/reject`, extra) })) reload();
    } }, "Reject"));
  }
  return buttons;
}

async function photosPage(state) {
  const photos = await api("GET", `/photos?state=${encodeURIComponent(state)}`);
  const tabs = [["pending", "To review"], ["rejected", "Rejected"], ["approved", "Approved"]];
  const figures = await Promise.all(photos.map(async (p) => {
    const figure = await photo(p.id);
    figure.append(h("figcaption", {}, userLink(p.owner.id, p.owner.display_name)),
      h("figcaption", { class: "muted" }, time(p.created_at)),
      h("div", { class: "actions" }, reviewButtons(p)));
    return figure;
  }));
  show(h("h2", {}, "Photos"),
    h("div", { class: "tabs" }, tabs.map(([key, label]) =>
      h("a", { href: `#/photos?state=${key}`, class: key === state ? "on" : null }, label))),
    card(null, state === "pending" ? h("p", { class: "muted" }, "Oldest first. This is not identity verification: check only that the photo shows a real person and follows the guidelines.") : null,
      figures.length ? h("div", { class: "photos" }, figures) : h("p", { class: "muted" }, "Nothing here.")));
}

async function usersPage(q) {
  const input = h("input", { type: "search", value: q, placeholder: "Name or member ID" });
  const form = h("form", { class: "inline", onsubmit: (e) => { e.preventDefault(); location.hash = `#/users?q=${encodeURIComponent(input.value.trim())}`; } },
    input, h("button", { class: "primary" }, "Search"));
  const users = await api("GET", `/users?q=${encodeURIComponent(q)}`);
  show(h("h2", {}, "Members"), card(null, form, h("p", { class: "muted" }, q ? "" : "Suspended members:"),
    table(["Name", "Account", "Joined"], users.map((u) => [[u.display_name ?? "—", badge(u.account_state), time(u.created_at)], u.id]),
      (id) => { location.hash = `#/users/${id}`; })));
}

async function userPage(id) {
  const u = await api("GET", `/users/${id}`);
  const buttons = [];
  if (!u.is_staff && u.account_state === "suspended") {
    buttons.push(h("button", { onclick: async () => { if (await decide({ title: "Reactivate this member?", hint: "Past removals and cancellations stay.", run: decision(`/users/${u.id}/reactivate`) })) reload(); } }, "Reactivate"));
  } else if (!u.is_staff && ["active", "pending"].includes(u.account_state)) {
    buttons.push(h("button", { class: "danger", onclick: async () => { if (await decide({ title: "Suspend this member?", hint: "They leave their upcoming events, the events they host are cancelled, their profile is hidden.", run: decision(`/users/${u.id}/suspend`) })) reload(); } }, "Suspend"));
  }
  show(h("h2", {}, u.display_name ?? "Member", " ", badge(u.account_state), u.is_staff ? " " : "", u.is_staff ? badge("staff") : ""),
    h("div", { class: "grid" },
      card("Profile", details([["ID", h("code", {}, u.id)], ["About", u.about || "—"], ["City", u.home_city_id],
        ["Onboarding", u.onboarding_state], ["Joined", time(u.created_at)]]), h("div", { class: "actions" }, buttons)),
      card("Photos", u.photos.length
        ? h("div", { class: "photos" }, await Promise.all(u.photos.map(async (p) => {
            const figure = await photo(p.id, `slot ${p.slot} · ${p.review_status}`);
            figure.append(h("div", { class: "actions" }, reviewButtons(p)));
            return figure;
          })))
        : h("p", { class: "muted" }, "No photos."))),
    card("Hosted events", table(["Title", "Status", "Visibility", "Starts"],
      u.hosted_events.map((e) => [[e.title, badge(e.status), badge(e.visibility), time(e.start_at)], e.id]),
      (eid) => { location.hash = `#/events/${eid}`; })),
    card("Reports about this member", table(["Target", "What", "Reason", "State", "Sent"],
      u.reports.map((r) => [[r.target_type, short(r.label) ?? "—", r.reason.replaceAll("_", " "), badge(r.state), time(r.created_at)], r.id]),
      (rid) => { location.hash = `#/reports/${rid}`; })),
    card("Decisions", actionsTable(u.actions)));
}

async function eventPage(id) {
  const e = await api("GET", `/events/${id}`);
  const ended = new Date(e.end_at) <= new Date();
  const buttons = [e.visibility === "hidden"
    ? h("button", { onclick: async () => { if (await decide({ title: "Show this event again?", run: decision(`/events/${e.id}/unhide`) })) reload(); } }, "Show event")
    : h("button", { class: "danger", onclick: async () => { if (await decide({ title: "Hide this event?", hint: "It leaves Discover, joins and chat stop; the host still sees it.", run: decision(`/events/${e.id}/hide`) })) reload(); } }, "Hide event")];
  if (e.status === "published" && !ended) {
    buttons.push(h("button", { class: "danger", onclick: async () => { if (await decide({ title: "Cancel this event?", hint: "Participants are notified: “Cancelled by SportHop moderators”.", run: decision(`/events/${e.id}/cancel`) })) reload(); } }, "Cancel event"));
  }
  const canCorrect = ended && e.status !== "cancelled";
  const attendance = (m) => {
    if (!canCorrect || m.role !== "participant" || m.status !== "accepted") return m.role === "participant" && m.status === "accepted" ? m.attendance : "—";
    const select = h("select", {}, ["unknown", "attended", "no_show"].map((a) => h("option", { value: a, selected: a === m.attendance }, a.replace("_", "-"))));
    select.onchange = async () => {
      const wanted = select.value;
      select.value = m.attendance;
      if (await decide({ title: `Mark ${m.display_name} as ${wanted.replace("_", "-")}?`,
        run: decision({ method: "PATCH", url: `/events/${e.id}/attendance` }, { user_id: m.user_id, attendance: wanted }) })) reload();
    };
    return select;
  };
  show(h("h2", {}, e.title, " ", badge(e.status), " ", badge(e.visibility)),
    card("Event", details([["Host", userLink(e.host.id, e.host.display_name)], ["Starts", time(e.start_at)], ["Ends", time(e.end_at)],
      ["Sport · city", `${e.sport_id} · ${e.city_id}`], ["Venue", e.venue_name], ["Capacity", e.capacity],
      ["Description", h("blockquote", {}, e.description ?? "")],
      ["Cancelled", e.cancelled_at ? `${time(e.cancelled_at)} — ${e.cancel_reason}` : "—"]]),
      h("div", { class: "actions" }, buttons)),
    card("Members", canCorrect ? h("p", { class: "muted" }, "Attendance can be corrected here after the event (no 7-day limit).") : null,
      table(["Name", "Role", "Status", "Attendance"],
        e.members.map((m) => [[userLink(m.user_id, m.display_name), m.role, badge(m.status), attendance(m)]]))),
    card("Decisions", actionsTable(e.actions)));
}

async function actionsPage() {
  show(h("h2", {}, "Decision log"), card(null, actionsTable(await api("GET", "/actions"))));
}

// Release numbers (SC-10). Aggregates only; test and demo accounts are left out by the server.
async function metricsPage(days) {
  const m = await api("GET", `/metrics?days=${encodeURIComponent(days)}`);
  const pct = (part, whole) => (whole ? `${Math.round((100 * part) / whole)}% (${part} of ${whole})` : "—");
  const hours = (value) => (value === null || value === undefined ? "—" : `${value} h`);
  const tabs = [["7", "7 days"], ["30", "30 days"], ["90", "90 days"]];
  show(h("h2", {}, "Metrics"),
    h("div", { class: "tabs" }, tabs.map(([key, label]) =>
      h("a", { href: `#/metrics?days=${key}`, class: key === String(m.days) ? "on" : null }, label))),
    h("div", { class: "grid" },
      card("Sign-ups", details([["Finished onboarding", pct(m.signups.completed, m.signups.started)]])),
      card("Photo review", details([["Approved", m.photo_approval_hours.count], ["Median wait", hours(m.photo_approval_hours.median)],
        ["90% within", hours(m.photo_approval_hours.p90)]])),
      card("Join requests", details([["Accepted", pct(m.requests.accepted, m.requests.decided)],
        ["Median time to accept", hours(m.requests.median_hours_to_accept)]])),
      card("Attendance", h("p", { class: "muted" }, "Accepted players of events that ended. Unknown = not marked by the host, not a no-show."),
        details([["Attended", pct(m.attendance.attended, m.attendance.players)], ["No-show", pct(m.attendance.no_show, m.attendance.players)],
          ["Unknown", pct(m.attendance.unknown, m.attendance.players)]])),
      card("Played again within 30 days", details([["Players", pct(m.repeat_30d.returned, m.repeat_30d.players)]])),
      card("Chat", details([["Messages sent", m.messages.sent], ["Send failures (from the apps)", m.messages.send_failures]])),
      card("Right now: queues", details([["Open reports", `${m.moderation.open_reports} (${m.moderation.urgent_reports} urgent)`],
        ["Oldest open report", hours(m.moderation.oldest_report_hours)], ["Photos to review", m.moderation.pending_photos],
        ["Oldest photo waiting", hours(m.moderation.oldest_photo_hours)], ["Account deletions waiting", m.moderation.deletions_waiting],
        ["Background jobs waiting / failed", `${m.outbox.pending} / ${m.outbox.failed}`],
        ["Oldest overdue job", m.outbox.oldest_due_minutes === null ? "—" : `${m.outbox.oldest_due_minutes} min`]])),
      card("API errors", h("p", { class: "muted" }, "Not stored in the database: Supabase → Edge Functions → api → Invocations shows the error rate."))),
    h("p", { class: "muted" }, `Last ${m.days} days · test and demo accounts excluded · ${time(m.generated_at)}`));
}

function actionsTable(actions) {
  const target = (a) => a.target_type === "user" ? userLink(a.target_id, a.target_label ?? "member")
    : a.target_type === "event" ? eventLink(a.target_id, a.target_label ?? "event") : a.target_type;
  return table(["When", "Moderator", "Action", "Target", "Reason / note", "Case"],
    actions.map((a) => [[time(a.created_at), a.moderator?.display_name ?? "—", a.action.replaceAll("_", " "), target(a),
      a.reason || "—", a.report_id ? h("a", { href: `#/reports/${a.report_id}` }, "view") : "—"]]));
}

// Boot -----------------------------------------------------------------------------------------

document.getElementById("env").textContent = config.environment;
supabase.auth.onAuthStateChange((event) => { if (event === "SIGNED_OUT") start(); });
start();
