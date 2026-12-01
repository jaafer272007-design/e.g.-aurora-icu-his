import { clearLastPatient } from './patientContext'
import { clearPreferences } from './preferences'
import { clearChatMemory } from './ai/chatMemory'
import { clearNavHover } from './navHover'

/* Session + three-layer, permission-based RBAC (Stage 9, auth in Stage 10.2).
   User → Role (JobTitle) → PermissionProfile → Permissions — roles are
   NEVER bound to permissions directly; both the profile and the permission
   set are COMPUTED from the JobTitle at read time via lookup (same rule as
   clock-computed states), never stored redundantly. The session persists
   ONLY { name, jobTitle, token? } in sessionStorage.

   Stage 10 Phase 2: real authentication. The login screen calls
   POST /api/auth/login; on success the session carries the issued JWT and
   adapters attach it as a Bearer token. When the auth API is unreachable
   (or VITE_API_BASE_URL is unset) the login falls back to the Stage 9
   LOCAL SESSION (no token, password not verified) so the prototype keeps
   working — same resilience pattern as the roster adapter. Profile and
   permissions are STILL derived from the JobTitle exactly as before;
   the JWT only adds server-verified identity. */

/* ---------------- Layer 1 — JobTitle (19 real titles) ---------------- */

export const JOB_TITLES = [
  'Consultant', 'Specialist', 'Senior Resident', 'Resident', 'Intern',
  'Pharmacist', 'Clinical Pharmacist',
  'Staff Nurse', 'Charge Nurse', 'Head Nurse',
  'Laboratory Technician', 'Radiology Technician',
  'Respiratory Therapist', 'Physiotherapist', 'Dietitian',
  'Receptionist', 'Billing Officer', 'Medical Records Officer',
  'Hospital Administrator', 'IT Administrator', 'System Administrator',
] as const

export type JobTitle = (typeof JOB_TITLES)[number]

/* ---------------- Layer 2 — PermissionProfile (8, independent) ---------------- */

export type PermissionProfile =
  | 'Doctor' | 'SeniorDoctor' | 'Nurse' | 'Administrator' | 'Pharmacist'
  | 'RespiratoryTherapist' | 'Ancillary' | 'AlliedHealth' | 'SystemAdministrator'

const TITLE_PROFILE: Record<JobTitle, PermissionProfile> = {
  /* Stage 11 F4 decision: Consultant derives SeniorDoctor — Doctor's
     superset plus the Consultant-tier observation authorities */
  Consultant: 'SeniorDoctor',
  Specialist: 'Doctor',
  'Senior Resident': 'Doctor',
  Resident: 'Doctor',
  Intern: 'Doctor',
  Pharmacist: 'Pharmacist',
  'Clinical Pharmacist': 'Pharmacist',
  'Staff Nurse': 'Nurse',
  'Charge Nurse': 'Nurse',
  'Head Nurse': 'Nurse',
  'Laboratory Technician': 'Ancillary',
  'Radiology Technician': 'Ancillary',
  'Respiratory Therapist': 'RespiratoryTherapist',
  Physiotherapist: 'AlliedHealth',
  Dietitian: 'AlliedHealth',
  Receptionist: 'Administrator',
  'Billing Officer': 'Administrator',
  'Medical Records Officer': 'Administrator',
  'Hospital Administrator': 'Administrator',
  /* User Management design (§5): the System Administrator is IT/system —
     manages who exists and what access they have, and gets NO clinical
     access ever. The IT Administrator title moves to this profile (it was
     always the IT role); "System Administrator" is the design's name for
     the same authority. */
  'IT Administrator': 'SystemAdministrator',
  'System Administrator': 'SystemAdministrator',
}

/* ---------------- Layer 3 — Permissions ---------------- */

export type Permission =
  | 'patients.view'        // bed board, patient chart, timeline
  | 'orders.view'
  | 'orders.create'
  | 'orders.sign'
  | 'orders.modify'
  | 'orders.discontinue'
  | 'orders.implement'     // nursing implementation of active orders
  | 'meds.administer'      // MAR documentation (given / held / refused)
  | 'results.view'
  | 'results.acknowledge'
  | 'results.create'       // results audit PR: enter a lab/imaging result (producing service / future LIS)
  | 'results.document'     // Lab Result-Entry: manually document/transcribe a lab result (ICU bedside team)
  | 'results.correct'      // Lab Result Editing: Tier-2 correction of a documented result (Consultant-tier ONLY — never office admin)
  | 'notes.document'       // nursing tasks, I&O
  | 'handoff.document'     // SBAR handoff entry (Nurse ONLY — owner's 2026-07-18 decision). Fully GLOBAL since the Assignment Simplification: the #114 assignment gate is DROPPED — any nurse posts on any patient, like charting/administration (coverage gates NOTHING).
  | 'identity.correct'     // Structured Patient Name + National ID: audited identity correction (office Administrator — registration work, not clinical data)
  | 'ai.view'
  | 'admin.view'           // administrative landing view
  | 'adt.admit'            // Layer 2 ADT: open an encounter INTO A BED (doctor authority)
  | 'admissions.create'    // Inpatient Reception (Amendment 4): open an episode WITHOUT naming a bed. The split is by BED, not by endpoint — one admission path; naming a bed still costs adt.admit, which the office Administrator does not hold. The Receptionist job title already maps to the Administrator profile, so reception receives this by mapping, not by a new profile.
  | 'adt.discharge'        // Layer 2 ADT: close an encounter (doctor authority)
  | 'adt.transfer'         // Layer 2 ADT: move within the unit (nursing action)
  | 'beds.assign'          // Ward §6 (PR A1): give a bed to an already-admitted BEDLESS patient — the awaiting-bed list's one action. Distinct from beds.manage (registry admin, not placement) and adt.admit (doctor authority; admitting INTO a bed). Office Administrator + Nurse, and since the owner's 2026-12-01 decision Doctor + SeniorDoctor too (the doctor or nurse places a patient the receptionist registered). Recording the diagnosis/attending with the bed costs observations.record on top — never the office profile.
  | 'users.manage'         // user administration mutations (System Administrator ONLY — moved from the office profile by the User Management design)
  | 'users.view'           // read the account list (System Administrator ONLY)
  | 'formulary.manage'     // Layer 4: maintain the drug formulary (Pharmacy authority)
  | 'labcatalog.manage'    // Layer 4 phase 2: maintain the lab test catalogue (Laboratory authority)
  | 'ordersets.manage'     // author order sets — clinical protocols, SENIOR medical authorship (moved Pharmacist → SeniorDoctor, 2026-07-20)
  | 'observations.record'  // Stage 11 §4 (F1): chart a bedside observation (any doctor or nurse)
  | 'observations.correct' // Stage 11 §8 (F2): tier-2 retrospective correction (Consultant-tier ONLY — never office admin)
  | 'observations.configure' // Stage 11 §3 (F3): group enablement (same Consultant-tier home)
  | 'patients.measure'     // Weight & Height capture: record/correct the reference weight & height (any doctor or nurse — never office admin)
  | 'assignments.manage'   // Nurse coverage (opt-out model): carve/restore coverage exceptions — doctors have NO assignment concept (SeniorDoctor — the recorded interim; a future SeniorNurse profile holds the SAME atom). A clinical care decision — never on either administrator profile. Everyone with patients.view can SEE coverage; only managing is gated.
  | 'codestatus.set'       // Code Status SAFETY FIX: set/change an open encounter's code status (PHYSICIAN authority — Doctor/SeniorDoctor; never office admin)
  | 'codestatus.manage'    // Code Status SAFETY FIX: maintain the vocabulary (clinical governance — SeniorDoctor ONLY, the observations.configure precedent; never office admin)
  | 'imagingcatalog.manage' // Imaging Catalogue: maintain the study catalogue (CLINICAL — the lab-catalogue gating: Ancillary + SeniorDoctor; a DISTINCT atom from labcatalog.manage because radiology and the lab are different producing services; never office admin)
  | 'hospital.configure'   // Config Home + Hospital Identity: manage the install's identity (name/unit/short name/letterhead address) — ADMINISTRATIVE, not clinical (the identity.correct precedent): office Administrator; the split holds (clinical vocabularies stay on clinical profiles)
  | 'beds.manage'          // Bed Registry: add/retire/reactivate the unit's beds (VALIDATOR'S DECISION: SeniorDoctor — unit command — AND office Administrator — facility config; beds are places, not patient data, so the clinical exclusion is untouched). Never rename, never delete; retire refused while occupied.
  | 'dispositions.manage'  // Configuration Vocabularies: maintain the discharge-disposition vocabulary (CLINICAL governance — SeniorDoctor ONLY, the codestatus.manage precedent; never office admin). 'died' is reserved-unretireable; isDeath is immutable at creation.
  | 'isolation.manage'     // Configuration Vocabularies: maintain the IPC isolation-type vocabulary (CLINICAL governance — SeniorDoctor ONLY; never office admin). Setting a PATIENT's isolation rides observations.record, exactly the codestatus.set split.
  | 'shifts.manage'        // Configuration Vocabularies: maintain the working-shift vocabulary (OPERATIONAL/clinical governance — SeniorDoctor ONLY; never office admin). Since the Assignment Simplification nothing references shifts at assignment time (the opt-out model has no per-assignment shift); the vocabulary remains hospital data and historical #114 rows keep resolving their stored codes.
  | 'frequencies.manage'   // Configuration Vocabularies: maintain the NAMED medication-frequency vocabulary (PHARMACY governance — Pharmacist ONLY, the formulary.manage precedent). The structured q<n>h pattern stays code, never a hospital list.
  | 'backup.manage'
  | 'backup.status.view'      // backup ruling 2: READ the backup health status (the shell banner's atom) — split from backup.manage so reading "last backup 6 days ago" never carries restore authority
  | 'attachments.view'     // File Attachments: read/open attached files — the chart's CLINICAL tier (granted exactly where results.view is; the identity-tier office Administrator is excluded as from the orders/results/ai panes)
  | 'attachments.add'      // File Attachments: upload a file to a patient's chart — a CLINICAL WRITE, on the documenting roles only (Doctor/SeniorDoctor/Nurse/Ancillary). Retraction has no atom: Tier-1 = uploader + 5-min window, Tier-2 rides results.correct        // Backup & DR (the hard go-live gate): the Backup & Recovery area — run/verify/test-restore backups, rotate the key, read the immutable audit (IT OPERATIONS — System Administrator ONLY per the design's §1 owner decision; every clinical profile 403s). Backups are opaque encrypted blobs: managing them never reads patient data, so the profile's clinical exclusion is untouched.

/* Provisional permission sets (finer-grained permissions come in a later
   stage) — all 7 profiles carry REAL sets now; the four view-only profiles
   reuse the proven view-only pattern rather than empty placeholders. */
const PROFILE_PERMISSIONS: Record<PermissionProfile, readonly Permission[]> = {
  /* full order/med authority (locked decision) */
  Doctor: [
    'patients.view', 'orders.view', 'orders.create', 'orders.sign',
    'orders.modify', 'orders.discontinue', 'results.view',
    'results.acknowledge', 'results.document', 'notes.document', 'ai.view',
    'adt.admit', 'admissions.create', 'adt.discharge', 'observations.record', 'patients.measure',
    'codestatus.set', 'beds.assign', 'attachments.view', 'attachments.add',
  ],
  /* Stage 11 F4: Doctor's SUPERSET + the Consultant-tier observation
     authorities (correct/configure). HARD CONSTRAINT: these never sit
     on the office Administrator profile. */
  /* labcatalog.manage joined SeniorDoctor with Option B (Catalogue Test
     Management) — ALONGSIDE Ancillary, a flagged additive reconciliation
     (see server Rbac.cs): Consultants define/retire structured tests; the
     laboratory keeps its recorded authority; office admin stays excluded. */
  SeniorDoctor: [
    'patients.view', 'orders.view', 'orders.create', 'orders.sign',
    'orders.modify', 'orders.discontinue', 'results.view',
    'results.acknowledge', 'results.document', 'results.correct',
    'labcatalog.manage', 'ordersets.manage', 'notes.document', 'ai.view',
    'adt.admit', 'admissions.create', 'adt.discharge', 'observations.record',
    'observations.correct', 'observations.configure', 'patients.measure',
    'assignments.manage', 'codestatus.set', 'codestatus.manage',
    'imagingcatalog.manage', 'beds.manage', 'beds.assign',
    'dispositions.manage', 'isolation.manage', 'shifts.manage',
    'attachments.view', 'attachments.add',
  ],
  /* administer + document only — cannot originate orders (locked decision).
     results.document (Lab Result-Entry): the ICU bedside team transcribes
     paper central-lab reports and enters bedside ABGs — a distinct atom
     from the producing-service results.create (kept on Ancillary). */
  Nurse: [
    'patients.view', 'orders.view', 'orders.implement', 'meds.administer',
    'notes.document', 'handoff.document', 'results.view', 'results.document', 'ai.view', 'adt.transfer',
    'beds.assign', 'observations.record', 'patients.measure', 'attachments.view', 'attachments.add',
  ],
  /* administrative landing view + census-level board + user administration */
  /* users.manage MOVED to the System Administrator (User Management
     design §5) — the office profile keeps its administrative landing and
     operational patient list but no longer manages accounts */
  /* identity.correct (Structured Patient Name + National ID §3): the
     FLAGGED authority, stated — correcting a patient's legal name /
     national ID / DOB is REGISTRATION work and identity is NOT clinical
     data, so it sits on the office profile (the clinical exclusion is
     untouched). */
  /* hospital.configure (Config Home + Hospital Identity): the
     hospital's name/unit/short name/letterhead address are the
     ADMINISTRATIVE face of the institution — no clinical data, so the
     locked clinical exclusion is untouched (finally a config surface
     that IS the office profile's). The System Administrator does NOT
     hold it — accounts, not identity. */
  Administrator: ['admin.view', 'patients.view', 'identity.correct', 'hospital.configure', 'beds.manage',
    'beds.assign', 'admissions.create', 'backup.status.view'],
  /* the highest-privilege authority: controls who can reach patient data
     while never reaching it (no clinical atoms, not even patients.view).
     backup.manage: backup/restore is IT operations (design §1) — and an
     encrypted backup is opaque, so the exclusion above still holds. */
  SystemAdministrator: ['users.manage', 'users.view', 'backup.manage', 'backup.status.view'],
  /* medication-chart review + Layer 4: maintaining the formulary is
     PHARMACY's authority (the same polarity flip as results.create on
     Ancillary — doctors/nurses/administrators are 403'd on mutations) */
  Pharmacist: ['patients.view', 'orders.view', 'results.view', 'attachments.view', 'formulary.manage',
    'frequencies.manage'],
  /* vent-focused: orders, ABGs, and risk trajectories, view-only */
  RespiratoryTherapist: ['patients.view', 'orders.view', 'results.view', 'ai.view', 'attachments.view'],
  /* lab/radiology technicians: pending order worklist + results; entering
     a RESULT via results.create is the producing service's authority
     (results audit PR / future LIS feed) — doctors/nurses are 403'd on
     create, the usual polarity flip. The manual documentation path is a
     SEPARATE atom (results.document, on the clinical profiles) — the two
     authorities are reconciled, not merged. */
  Ancillary: ['patients.view', 'orders.view', 'results.view', 'results.create', 'labcatalog.manage', 'imagingcatalog.manage', 'attachments.view', 'attachments.add'],
  /* physio/dietitian: chart + results, view-only */
  AlliedHealth: ['patients.view', 'results.view', 'attachments.view'],
}

/* profile landing view — what "Dashboard" resolves to */
const PROFILE_LANDING: Record<PermissionProfile, string> = {
  Doctor: '/workspace',
  SeniorDoctor: '/workspace',
  Nurse: '/nurse',
  Administrator: '/admin',
  SystemAdministrator: '/admin/users',
  Pharmacist: '/beds',
  RespiratoryTherapist: '/beds',
  Ancillary: '/beds',
  AlliedHealth: '/beds',
}

/* ---------------- derivation (computed at read time, never stored) ---------------- */

export const profileOf = (title: JobTitle): PermissionProfile => TITLE_PROFILE[title]

export const permissionsOf = (title: JobTitle): readonly Permission[] =>
  PROFILE_PERMISSIONS[TITLE_PROFILE[title]]

export const hasPermission = (title: JobTitle, permission: Permission): boolean =>
  permissionsOf(title).includes(permission)

export const landingRouteOf = (title: JobTitle): string =>
  PROFILE_LANDING[TITLE_PROFILE[title]]

/* ------------- session (sessionStorage: name + JobTitle + optional JWT) ------------- */

export interface Session {
  name: string
  jobTitle: JobTitle
  /** JWT issued by POST /api/auth/login (Stage 10 Phase 2); absent on the
   *  Stage 9 local-session fallback. Attached as a Bearer token by the
   *  API adapters — permissions are NEVER read from it client-side. */
  token?: string
}

const STORAGE_KEY = 'aurora.session'

export function getSession(): Session | null {
  try {
    const raw = sessionStorage.getItem(STORAGE_KEY)
    if (!raw) return null
    const parsed = JSON.parse(raw) as Partial<Session>
    if (typeof parsed.name === 'string' && parsed.name.trim() &&
        (JOB_TITLES as readonly string[]).includes(parsed.jobTitle as string)) {
      return {
        name: parsed.name,
        jobTitle: parsed.jobTitle as JobTitle,
        ...(typeof parsed.token === 'string' && parsed.token ? { token: parsed.token } : {}),
      }
    }
  } catch { /* corrupted/absent storage → signed out */ }
  return null
}

/** the current session's Bearer token, if the sign-in was API-authenticated */
export function getToken(): string | null {
  return getSession()?.token ?? null
}

/** whether the CURRENT session's role holds `permission`. For code that must
 *  not even ASK the server for data the role cannot read: in production a
 *  refused (403) read raises the app-wide access refusal, so a background
 *  read of another role's data locks the whole screen (the restricted-role
 *  lock-out — Receptionist / Physiotherapist). No session → false. The
 *  server enforces regardless; this only stops the client asking. */
export function sessionMay(permission: Permission): boolean {
  const s = getSession()
  return s !== null && hasPermission(s.jobTitle, permission)
}

export function signIn(name: string, jobTitle: JobTitle, token?: string): void {
  sessionStorage.setItem(STORAGE_KEY, JSON.stringify(token ? { name, jobTitle, token } : { name, jobTitle }))
}

export function signOut(): void {
  sessionStorage.removeItem(STORAGE_KEY)
  /* the cross-section patient context is USER context — a role switch in
     the same tab must never inherit the previous user's patient */
  clearLastPatient()
  /* preferences follow the same discipline (Settings design §1.1A):
     tab/session-scoped USER context, cleared with the session */
  clearPreferences()
  /* the AI chat's conversation memory is USER context too — the next
     sign-in (any role) must never inherit the previous user's questions */
  clearChatMemory()
  /* the sidebar's shared mouse hover (lib/navHover.ts) is in-memory
     screen state — the next sign-in starts with the rail collapsed */
  clearNavHover()
}

/** "Dr. Sara Rahman" → "sara.rahman" — deterministic demo username.
 *  The SAME derivation generates server/Data/users-seed.json, so the
 *  fallback local login and the real user table always agree. */
export function usernameOf(name: string): string {
  return name
    .replace(/^(Dr\.|RN|RT)\s+/, '')
    .toLowerCase()
    .replace(/\s+/g, '.')
    .replace(/[^a-z.-]/g, '')
}

/** "Dr. Sara Rahman" → "SR" (title prefixes ignored) */
export function initialsOf(name: string): string {
  const words = name.replace(/^(Dr\.|RN|RT)\s+/, '').split(/\s+/).filter(Boolean)
  return words.slice(0, 2).map(w => w[0]).join('').toUpperCase() || '—'
}

/* ---------------- preset sample staff (one per JobTitle, Stage 9 demo) ---------------- */

export const SAMPLE_STAFF: readonly Session[] = [
  { name: 'Dr. Sara Rahman', jobTitle: 'Consultant' },
  { name: 'Dr. Liam Osei', jobTitle: 'Specialist' },
  { name: 'Dr. Yara Haddad', jobTitle: 'Senior Resident' },
  { name: 'Dr. Jonas Weber', jobTitle: 'Resident' },
  { name: 'Dr. Amina Diallo', jobTitle: 'Intern' },
  { name: 'Samir Qassem', jobTitle: 'Pharmacist' },
  { name: 'Anna Kovacs', jobTitle: 'Clinical Pharmacist' },
  { name: 'RN Maya Chen', jobTitle: 'Staff Nurse' },
  { name: 'RN Priya Patel', jobTitle: 'Charge Nurse' },
  { name: 'RN Daniel Okoro', jobTitle: 'Head Nurse' },
  { name: 'Noor Al-Amin', jobTitle: 'Laboratory Technician' },
  { name: 'Pablo Reyes', jobTitle: 'Radiology Technician' },
  { name: 'RT Dina Silva', jobTitle: 'Respiratory Therapist' },
  { name: 'Marco Bianchi', jobTitle: 'Physiotherapist' },
  { name: 'Sofia Lindgren', jobTitle: 'Dietitian' },
  { name: 'Huda Nasser', jobTitle: 'Receptionist' },
  { name: 'Kofi Mensah', jobTitle: 'Billing Officer' },
  { name: 'Emma Larsson', jobTitle: 'Medical Records Officer' },
  { name: 'Yusuf Karim', jobTitle: 'Hospital Administrator' },
  { name: 'Alex Novak', jobTitle: 'IT Administrator' },
]
