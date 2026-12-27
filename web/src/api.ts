// Shapes of the data the Java API returns. These mirror the Java records
// AlertSummary and AlertDetail, so TypeScript catches a typo in a field name
// before the page ever runs.

export type Verdict = 'REAL' | 'NOISE' | null

export interface AlertSummary {
  id: number
  candidateName: string
  referenceName: string
  totalWeight: number
  candidateDownloads: number
  referenceDownloads: number
  verdict: Verdict
  createdAt: string
}

export interface ClueEvidence {
  comparator: string
  level: 'STRONG' | 'WEAK' | 'NONE'
  rawScore: number
  weight: number
}

export interface AlertDetail extends AlertSummary {
  threshold: number
  publisher: string | null
  repositoryUrl: string | null
  evidence: ClueEvidence[]
}

// Snapshot mode: a build-time switch for when the AWS backend is torn down.
// Built with VITE_SNAPSHOT=true, the dashboard reads JSON files saved from the
// live API (web/public/snapshot) instead of calling it. Without the switch,
// everything below works exactly as normal.
export const SNAPSHOT_MODE = import.meta.env.VITE_SNAPSHOT === 'true'
export const SNAPSHOT_DATE = '16 Dec 2026'

// Every call goes to /api/..., which Vite forwards to the Java app in
// development, and nginx forwards in Docker.
async function request<T>(path: string, init?: RequestInit): Promise<T> {
  const response = await fetch(path, init)
  if (!response.ok) {
    throw new Error(`${response.status} ${response.statusText} for ${path}`)
  }
  return response.json() as Promise<T>
}

export function listAlerts(): Promise<AlertSummary[]> {
  return request<AlertSummary[]>(
    SNAPSHOT_MODE ? '/snapshot/alerts.json' : '/api/alerts?limit=100',
  )
}

export function getAlert(id: number): Promise<AlertDetail> {
  return request<AlertDetail>(
    SNAPSHOT_MODE ? `/snapshot/alerts/${id}.json` : `/api/alerts/${id}`,
  )
}

export function setVerdict(id: number, verdict: 'REAL' | 'NOISE') {
  return request<{ id: number; verdict: string }>(`/api/alerts/${id}/verdict`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ verdict }),
  })
}