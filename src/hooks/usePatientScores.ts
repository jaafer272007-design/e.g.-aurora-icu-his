import { useEffect, useState } from 'react'
import { getEncounters, getLabDraws, getObservations, getPatientOrders } from '../lib/api'
import { computeNews2, computeSofa, type News2Computation, type SofaComputation } from '../lib/scoring'
import { deriveSeverity, type DerivedSeverity } from '../lib/scoring/display'
import { sessionMay } from '../lib/session'
import type { Observation } from '../lib/api/types'

export type ScoreState = 'loading' | 'ready' | 'unavailable'

export interface PatientScores {
  state: ScoreState
  news2: News2Computation | null
  sofa: SofaComputation | null
  /** worst-of {NEWS2 band, SOFA sub-scores} — see scoring/display.ts */
  severity: DerivedSeverity
  /** the raw FULL-CHART observations behind NEWS2 — reused for the
   *  latest-observations projection so one fetch feeds both */
  observations: Observation[] | null
  /** true when the signed-in role may not read SOFA's inputs (lab results
   *  AND orders — Physiotherapist/Dietitian lack orders, the office
   *  Administrator lacks both): SOFA is then NOT computed (`sofa` null) —
   *  never computed from the half the role can see, which would understate
   *  it — and the card says why instead of "unavailable" */
  sofaRestricted: boolean
  /** epoch ms these scores were COMPUTED — null while loading or when the
   *  observation domain was unreachable. Surfaced by <DataAge> because the
   *  screens around it now poll their LIST reads while scores still do not
   *  (see useLive.ts): a board must never let a fresh census imply an
   *  equally fresh score. Goes away as a distinct age when scoring moves
   *  server-side and rides the polled payload (step 3). */
  fetchedAt: number | null
}

const EMPTY = (state: ScoreState): PatientScores =>
  ({ state, news2: null, sofa: null, severity: 'unscored', observations: null, fetchedAt: null, sofaRestricted: false })

/* ONE fetch+compute path for every score-derived surface (score cards,
   observation tiles, digital twin, severity dots). The inputs preserve
   the pre-existing per-score scopes EXACTLY, so the computed scores are
   unchanged by this consolidation:
     · NEWS2 reads the FULL chart (the retired useNews2 hook's input);
     · SOFA reads the OPEN encounter's chart when one exists — else the
       full chart — plus labs / orders / encounter weight (the old
       SofaCard inline fetch, verbatim).
   null = the real-only observation domain is unreachable → every
   consumer shows its honest unavailable/neutral state (nothing is
   fabricated; the no-reassuring-default rule). */
export async function fetchPatientScores(patientId: string): Promise<Omit<PatientScores, 'state' | 'fetchedAt'> | null> {
  /* ROLE-SCOPED READS (the restricted-role lock-out fix): SOFA's lab and
     order inputs are read ONLY by a role that may read both. Asking anyway
     drew a 403 that, in production, replaced the whole app with the access
     refusal — on the bed board (one fetch per bed) and the chart alike. */
  const sofaReadable = sessionMay('results.view') && sessionMay('orders.view')
  const encs = await getEncounters({ patientId, status: 'open' }).catch(() => [])
  const enc = encs[0]
  const [labs, obsAll, obsEnc, orders] = await Promise.all([
    sofaReadable ? getLabDraws(patientId) : Promise.resolve(null),
    getObservations(patientId),
    sofaReadable && enc ? getObservations(patientId, enc.encounterId) : Promise.resolve(null),
    sofaReadable ? getPatientOrders(patientId) : Promise.resolve(null),
  ])
  if (obsAll === null || (sofaReadable && enc && obsEnc === null)) return null
  const now = new Date()
  const news2 = computeNews2({ observations: obsAll, now })
  const sofa = sofaReadable
    ? computeSofa({
      labs: labs!,
      observations: enc ? obsEnc! : obsAll,
      orders: orders!,
      weightKg: enc?.weightKg ?? null,
      now,
    })
    : null
  const derived = deriveSeverity(news2, sofa)
  /* a role that cannot see SOFA is never shown green: a low NEWS2 cannot
     rule out organ failure SOFA would have flagged (the no-reassuring-
     default rule — partial data may refuse reassurance, never grant it).
     Danger NEWS2 itself shows (high / medium) still surfaces. */
  const severity = !sofaReadable && derived === 'stable' ? 'unscored' : derived
  return { news2, sofa, severity, observations: obsAll, sofaRestricted: !sofaReadable }
}

/** scores for ONE patient — recomputes on patientId change (opening the
 *  patient re-reads the chart; a live charting refresh is a later
 *  refinement, unchanged from the retired useNews2). '' = no patient: no
 *  read, the neutral loading state.
 *
 *  PATIENT-KEYED (ICU update 2026-10-15): the result is held WITH the
 *  patientId it was computed for, so the render that switches patients
 *  already returns the loading state — the previous patient's scores and
 *  observations are never shown under the new patient for even one
 *  render, and a late result for the old patient is discarded (stale). */
export function usePatientScores(patientId: string): PatientScores {
  const [held, setHeld] = useState<{ key: string; scores: PatientScores }>({ key: '', scores: EMPTY('loading') })

  useEffect(() => {
    let stale = false
    setHeld({ key: patientId, scores: EMPTY('loading') })
    if (!patientId) return
    fetchPatientScores(patientId)
      .then(r => { if (!stale) setHeld({ key: patientId, scores: r ? { state: 'ready', fetchedAt: Date.now(), ...r } : EMPTY('unavailable') }) })
      .catch(() => { if (!stale) setHeld({ key: patientId, scores: EMPTY('unavailable') }) })
    return () => { stale = true }
  }, [patientId])

  return held.key === patientId ? held.scores : EMPTY('loading')
}

/** What a chart that does NOT show scores needs: the patient's full-chart
 *  observations only. */
export interface PatientObservations {
  state: ScoreState
  /** the same full-chart read the score path projects the latest
   *  observations from — null while loading or when unreachable */
  observations: Observation[] | null
  fetchedAt: number | null
}

/** the chart's observations WITHOUT scores — the NURSE's patient chart
 *  hides SOFA and NEWS2 (owner's decision, 2026-10-15), so it reads exactly
 *  the full chart the latest-observations card projects from (the read
 *  NEWS2 consumes) and nothing else: no labs / orders / encounter fan-out,
 *  no score computed that nothing would show. Score formulas and every
 *  other consumer are untouched. Same patient keying as usePatientScores;
 *  '' = no read. */
export function usePatientObservations(patientId: string): PatientObservations {
  const none = (state: ScoreState): PatientObservations => ({ state, observations: null, fetchedAt: null })
  const [held, setHeld] = useState<{ key: string; obs: PatientObservations }>({ key: '', obs: none('loading') })

  useEffect(() => {
    let stale = false
    setHeld({ key: patientId, obs: none('loading') })
    if (!patientId) return
    getObservations(patientId)
      .then(o => { if (!stale) setHeld({ key: patientId, obs: o ? { state: 'ready', observations: o, fetchedAt: Date.now() } : none('unavailable') }) })
      .catch(() => { if (!stale) setHeld({ key: patientId, obs: none('unavailable') }) })
    return () => { stale = true }
  }, [patientId])

  return held.key === patientId ? held.obs : none('loading')
}

/** What a board knows about its severity map: the scores themselves, plus
 *  WHEN the set finished computing. The timestamp exists because the boards
 *  around it now poll their list reads while this does not — a fresh census
 *  must never imply an equally fresh score (see useLive.ts / <DataAge>). */
export interface DerivedSeverities {
  byId: Record<string, PatientScores>
  /** epoch ms the whole current id set finished resolving — null while any
   *  patient is still in flight, and null for an empty board */
  fetchedAt: number | null
}

/** board-level fan-out (bed board, worklists): one PatientScores per id.
 *  A missing key is still loading — render it as the neutral unscored
 *  state, never a fabricated verdict. Each patient resolves
 *  independently, so early cards colour while late ones still load. */
export function useDerivedSeverities(patientIds: string[]): DerivedSeverities {
  const [map, setMap] = useState<Record<string, PatientScores>>({})
  const [fetchedAt, setFetchedAt] = useState<number | null>(null)
  const key = patientIds.join('|')

  /* NOTE (staleness): this recomputes only when the SET of ids changes.
     The boards that call it now poll their list read, so an admission or a
     discharge DOES change the set and re-scores the board — but a new
     observation charted on another device for a patient already on the list
     does NOT, because the id set is unchanged. That gap is real, is the
     reason `fetchedAt` is reported separately, and closes when scoring moves
     server-side onto the polled payload (step 3). Until then the boards say
     "Scores as of HH:MM" out loud rather than letting the census speak for
     the scores. */
  useEffect(() => {
    let stale = false
    setMap({})
    setFetchedAt(null)
    if (!key) return
    const ids = key.split('|')
    let remaining = ids.length
    for (const id of ids) {
      fetchPatientScores(id)
        .then(r => { if (!stale) setMap(m => ({ ...m, [id]: r ? { state: 'ready', fetchedAt: Date.now(), ...r } : EMPTY('unavailable') })) })
        .catch(() => { if (!stale) setMap(m => ({ ...m, [id]: EMPTY('unavailable') })) })
        /* the set's age is the moment the LAST patient resolved — stamping
           on the first would claim a freshness the slow ones do not have.
           Runs on the failure path too: a board of unavailable scores has
           still finished, and must not read as "still loading" forever. */
        .finally(() => { if (!stale && --remaining === 0) setFetchedAt(Date.now()) })
    }
    return () => { stale = true }
  }, [key])

  return { byId: map, fetchedAt }
}
