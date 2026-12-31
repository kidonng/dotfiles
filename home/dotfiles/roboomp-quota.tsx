#!/usr/bin/env bun
// @jsxImportSource @stencil-hq/tern
/**
 * roboomp-quota — monitor a GitHub user's remaining roboomp submission budget.
 *
 * roboomp (https://github.com/stencil-hq/roboomp) admits webhook submissions
 * through a per-login sliding window (src/robomp/server.py:381-442, db.py:2084)
 * and adds a 👀 reaction only after admission (server.py:444-457).
 * This script reconstructs that budget from public GitHub data:
 *   - /users/<login>/events/public gives the user's candidate submissions;
 *   - roboomp's fresh 👀 reaction timestamp marks an accepted submission.
 *
 * Views are drawn with the Tern Surface Protocol (@stencil-hq/tern) and fall
 * back to the SDK's plain renderer outside Tern. The SDK is resolved by Bun's
 * on-demand install when there is no local node_modules.
 *
 * Defaults mirror roboomp's built-in limits: 3 / 3600s for regular accounts,
 * 10 / 3600s for CONTRIBUTOR, unlimited for OWNER/MEMBER/COLLABORATOR and
 * ROBOMP_RATE_LIMIT_UNLIMITED. The association tier is read from the latest
 * candidate update; override with --cap.
 *
 * Known blind spot: an event accepted into the queue whose handler later drops
 * it silently (e.g. a comment on an untriaged issue) spends budget but gets no
 * 👀, so public evidence cannot count it.
 */

import {
  connect,
  plain,
  print,
  span,
  type Key,
  type KvItem,
  type Session,
  type TableCol,
  type TableRow,
  type Tone,
} from "@stencil-hq/tern";

const API = "https://api.github.com";
const REACTION_MATCH_TOLERANCE_MS = 10_000;

type CandidateKind = "issue" | "issue_comment" | "review_comment" | "pull_request";

interface Candidate {
  id: string;
  kind: CandidateKind;
  action: string;
  repo: string;
  number: number;
  commentId?: number;
  eventAt: number;
  url: string;
  reactionsPath: string;
  label: string;
}

interface Options {
  user?: string;
  bot: string;
  repos: string[];
  windowMs: number;
  defaultCap: number;
  contributorCap: number;
  unlimited: Set<string>;
  forceCap?: number | null; // undefined = derive from author_association
  watch: boolean;
  intervalSec: number;
  json: boolean;
}

interface Accepted {
  candidate: Candidate;
  at: number;
  expiresAt: number;
  via: "reaction" | "reopen-simulation";
}

interface Report {
  user: string;
  bot: string;
  repos: string[];
  association: string | null;
  cap: number | null;
  capReason: string;
  windowSeconds: number;
  now: string;
  used: number;
  remaining: number | null;
  nextRenewalAt: string | null;
  nextSlotAt: string | null;
  accepted: Array<{
    at: string;
    expiresAt: string;
    kind: CandidateKind;
    label: string;
    repo: string;
    number: number;
    url: string;
    via: string;
  }>;
  unacknowledged: Array<{
    at: string;
    kind: CandidateKind;
    label: string;
    repo: string;
    number: number;
    url: string;
  }>;
}

type SubmissionStatus = "accepted" | "unacknowledged";

interface SubmissionRow {
  id: string;
  status: SubmissionStatus;
  kind: CandidateKind;
  label: string;
  repo: string;
  number: number;
  at: string;
  expiresAt: string | null;
  via: string | null;
  url: string;
}

interface UiState {
  report: Report | null;
  selectedId: string | null;
  refreshing: boolean;
  error: string | null;
}

function usage(): never {
  console.log(`Usage: bun roboomp-quota.tsx [options]

Draws a live Tern view inside Tern (screen surface), a static flow surface for
one-shot output, and SDK plain text elsewhere. Use --json for machine output.

Options:
  --user <login>       GitHub login (default: authenticated user via gh/GITHUB_TOKEN)
  --bot <login>        Bot login (default: roboomp)
  --repo <owner/name>  Target repository, repeatable or comma-separated
                       (default: stencil-hq/tern)
  --window <seconds>   Rolling window (default: $ROBOMP_RATE_LIMIT_WINDOW_SECONDS or 3600)
  --cap <n|unlimited>  Force the cap instead of deriving it from author_association
  --watch              Poll continuously (default interval 30s; interactive screen in Tern)
  --interval <seconds> Watch poll interval (default: 30)
  --json               Print machine-readable JSON
  -h, --help           Show this help

Environment:
  GITHUB_TOKEN / GH_TOKEN                    GitHub API token (falls back to \`gh auth token\`)
  ROBOMP_RATE_LIMIT_WINDOW_SECONDS           Window seconds (default 3600)
  ROBOMP_RATE_LIMIT_DEFAULT                  Default cap (default 3)
  ROBOMP_RATE_LIMIT_CONTRIBUTOR              CONTRIBUTOR cap (default 10)
  ROBOMP_RATE_LIMIT_UNLIMITED                Comma-separated logins that bypass limits`);
  process.exit(0);
}

function fail(message: string): never {
  console.error(`roboomp-quota: ${message}`);
  process.exit(2);
}

function normalizeLogin(login: string | null | undefined): string {
  return String(login ?? "")
    .trim()
    .replace(/^@/, "")
    .replace(/\[bot\]$/i, "")
    .toLowerCase();
}

function parsePositiveNumber(raw: string | undefined, fallback: number, name: string): number {
  if (raw === undefined || raw === "") return fallback;
  const value = Number(raw);
  if (!Number.isFinite(value) || value <= 0) fail(`invalid ${name}: ${raw}`);
  return value;
}

function parseNonNegativeInt(raw: string | undefined, fallback: number, name: string): number {
  if (raw === undefined || raw === "") return fallback;
  const value = Number(raw);
  if (!Number.isInteger(value) || value < 0) fail(`invalid ${name}: ${raw}`);
  return value;
}

function parseArgs(argv: string[]): Options {
  const opts: Options = {
    user: process.env.GITHUB_USER,
    bot: "roboomp",
    repos: ["stencil-hq/tern"],
    windowMs:
      parsePositiveNumber(process.env.ROBOMP_RATE_LIMIT_WINDOW_SECONDS, 3600, "ROBOMP_RATE_LIMIT_WINDOW_SECONDS") *
      1000,
    defaultCap: parseNonNegativeInt(process.env.ROBOMP_RATE_LIMIT_DEFAULT, 3, "ROBOMP_RATE_LIMIT_DEFAULT"),
    contributorCap: parseNonNegativeInt(
      process.env.ROBOMP_RATE_LIMIT_CONTRIBUTOR,
      10,
      "ROBOMP_RATE_LIMIT_CONTRIBUTOR",
    ),
    unlimited: new Set(
      (process.env.ROBOMP_RATE_LIMIT_UNLIMITED ?? "")
        .split(",")
        .map(normalizeLogin)
        .filter(Boolean),
    ),
    watch: false,
    intervalSec: 30,
    json: false,
  };
  let reposSeen = false;

  for (let i = 0; i < argv.length; i++) {
    let arg = argv[i]!;
    let inline: string | undefined;
    if (arg.startsWith("--") && arg.includes("=")) {
      inline = arg.slice(arg.indexOf("=") + 1);
      arg = arg.slice(0, arg.indexOf("="));
    }
    const value = (name: string): string => {
      if (inline !== undefined) return inline;
      if (i + 1 >= argv.length) fail(`missing value for ${name}`);
      return argv[++i]!;
    };

    switch (arg) {
      case "-h":
      case "--help":
        usage();
      case "--user":
        opts.user = value("--user");
        break;
      case "--bot":
        opts.bot = value("--bot");
        break;
      case "--repo": {
        if (!reposSeen) {
          opts.repos = [];
          reposSeen = true;
        }
        for (const repo of value("--repo").split(",")) {
          const clean = repo.trim();
          if (!clean) continue;
          if (!/^[^/\s]+\/[^/\s]+$/.test(clean)) fail(`invalid --repo: ${repo}`);
          opts.repos.push(clean);
        }
        break;
      }
      case "--window":
        opts.windowMs = parsePositiveNumber(value("--window"), 3600, "--window") * 1000;
        break;
      case "--cap": {
        const raw = value("--cap");
        opts.forceCap = raw === "unlimited" ? null : parseNonNegativeInt(raw, 0, "--cap");
        break;
      }
      case "--watch":
        opts.watch = true;
        break;
      case "--interval":
        opts.intervalSec = parsePositiveNumber(value("--interval"), 30, "--interval");
        break;
      case "--json":
        opts.json = true;
        break;
      default:
        fail(`unknown option: ${arg} (use --help)`);
    }
  }
  opts.bot = normalizeLogin(opts.bot) || "roboomp";
  opts.repos = [...new Map(opts.repos.map((r) => [r.toLowerCase(), r])).values()];
  return opts;
}

function resolveToken(): string | null {
  const fromEnv = process.env.GITHUB_TOKEN?.trim() || process.env.GH_TOKEN?.trim();
  if (fromEnv) return fromEnv;
  try {
    const proc = Bun.spawnSync(["gh", "auth", "token"], { stdout: "pipe", stderr: "ignore" });
    if (proc.exitCode === 0) {
      const ghToken = proc.stdout.toString().trim();
      if (ghToken) return ghToken;
    }
  } catch {
    // gh not installed or not authenticated; fall back to unauthenticated requests.
  }
  return null;
}

let authToken: string | null = null;

async function api<T>(path: string, opts: { allow404?: boolean } = {}): Promise<T | null> {
  const headers: Record<string, string> = {
    Accept: "application/vnd.github+json",
    "User-Agent": "roboomp-quota",
    "X-GitHub-Api-Version": "2022-11-28",
  };
  if (authToken) headers.Authorization = `Bearer ${authToken}`;

  let response: Response | null = null;
  let lastError: unknown;
  for (let attempt = 0; attempt < 3; attempt++) {
    try {
      response = await fetch(`${API}${path}`, { headers, signal: AbortSignal.timeout(15_000) });
      break;
    } catch (error) {
      lastError = error;
      if (attempt < 2) {
        const { promise, resolve } = Promise.withResolvers<void>();
        setTimeout(resolve, 500 * (attempt + 1));
        await promise;
      }
    }
  }
  if (!response) {
    const message = lastError instanceof Error ? lastError.message : String(lastError);
    throw new Error(`GitHub API request failed for ${path}: ${message}`);
  }
  if (response.status === 404 && opts.allow404) return null;
  if (!response.ok) {
    let detail = "";
    try {
      const body = (await response.json()) as { message?: string };
      detail = body.message ? `: ${body.message}` : "";
    } catch {
      // ignore non-JSON error bodies
    }
    const remaining = response.headers.get("x-ratelimit-remaining");
    const reset = response.headers.get("x-ratelimit-reset");
    let hint = "";
    if (remaining === "0" && reset) {
      hint = ` (rate limit resets at ${new Date(Number(reset) * 1000).toISOString()})`;
    } else if (!authToken) {
      hint = " (unauthenticated request; run `gh auth login` or set GITHUB_TOKEN)";
    }
    throw new Error(`GitHub API ${response.status} for ${path}${detail}${hint}`);
  }
  return (await response.json()) as T;
}

interface GHEvent {
  id: string;
  type: string;
  actor?: { login?: string };
  repo?: { name?: string };
  created_at: string;
  payload?: Record<string, any>;
}

interface GHReaction {
  user?: { login?: string } | null;
  content: string;
  created_at: string;
}

async function fetchUserEvents(user: string, sinceMs: number): Promise<GHEvent[]> {
  const events: GHEvent[] = [];
  for (let page = 1; page <= 10; page++) {
    const batch = await api<GHEvent[]>(
      `/users/${encodeURIComponent(user)}/events/public?per_page=100&page=${page}`,
    );
    if (!batch || batch.length === 0) break;
    let reachedOld = false;
    for (const event of batch) {
      const at = Date.parse(event.created_at);
      if (Number.isFinite(at) && at < sinceMs) reachedOld = true;
      events.push(event);
    }
    if (batch.length < 100 || reachedOld) break;
  }
  return events;
}

function toCandidate(event: GHEvent, opts: Options, repoSet: Set<string>): Candidate | null {
  const repo = event.repo?.name ?? "";
  if (!repo || !repoSet.has(repo.toLowerCase())) return null;
  if (normalizeLogin(event.actor?.login) !== normalizeLogin(opts.user)) return null;
  const eventAt = Date.parse(event.created_at);
  if (!Number.isFinite(eventAt)) return null;
  const payload = event.payload ?? {};
  const action = typeof payload.action === "string" ? payload.action : "";
  const bot = opts.bot;
  const id = `${event.id}:${event.type}:${repo}:${eventAt}`;

  if (event.type === "IssuesEvent" && (action === "opened" || action === "reopened")) {
    const issue = payload.issue;
    if (!issue || issue.pull_request) return null;
    const number = Number(issue.number);
    if (!Number.isInteger(number)) return null;
    return {
      id,
      kind: "issue",
      action,
      repo,
      number,
      eventAt,
      url: issue.html_url ?? `https://github.com/${repo}/issues/${number}`,
      reactionsPath: `/repos/${repo}/issues/${number}/reactions`,
      label: `issue ${action}`,
    };
  }

  if (event.type === "IssueCommentEvent" && action === "created") {
    const comment = payload.comment;
    const issue = payload.issue;
    const commentId = Number(comment?.id);
    const number = Number(issue?.number);
    if (!Number.isInteger(commentId) || !Number.isInteger(number)) return null;
    // Conversation comments on incoming contributor PRs are routed to skip;
    // only bot-authored PR conversations enter the queue.
    if (issue?.pull_request && normalizeLogin(issue.user?.login) !== bot) return null;
    return {
      id,
      kind: "issue_comment",
      action,
      repo,
      number,
      commentId,
      eventAt,
      url: comment?.html_url ?? `https://github.com/${repo}/issues/${number}#issuecomment-${commentId}`,
      reactionsPath: `/repos/${repo}/issues/comments/${commentId}/reactions`,
      label: "issue comment",
    };
  }

  if (event.type === "PullRequestReviewCommentEvent" && action === "created") {
    const comment = payload.comment;
    const pr = payload.pull_request;
    const commentId = Number(comment?.id);
    const number = Number(pr?.number);
    if (!Number.isInteger(commentId) || !Number.isInteger(number)) return null;
    if (normalizeLogin(pr?.user?.login) !== bot) return null;
    return {
      id,
      kind: "review_comment",
      action,
      repo,
      number,
      commentId,
      eventAt,
      url: comment?.html_url ?? `https://github.com/${repo}/pulls/${number}`,
      reactionsPath: `/repos/${repo}/pulls/comments/${commentId}/reactions`,
      label: "pr review comment",
    };
  }

  if (
    event.type === "PullRequestEvent" &&
    (action === "opened" || action === "reopened" || action === "ready_for_review")
  ) {
    const pr = payload.pull_request;
    const number = Number(pr?.number);
    if (!Number.isInteger(number) || pr?.draft) return null;
    if (normalizeLogin(pr?.user?.login) === bot) return null;
    return {
      id,
      kind: "pull_request",
      action,
      repo,
      number,
      eventAt,
      url: pr?.html_url ?? `https://github.com/${repo}/pull/${number}`,
      reactionsPath: `/repos/${repo}/issues/${number}/reactions`,
      label: `pull request ${action}`,
    };
  }

  return null;
}

async function fetchBotEyesTimes(candidate: Candidate, bot: string): Promise<number[]> {
  const times: number[] = [];
  for (let page = 1; page <= 10; page++) {
    const reactions = await api<GHReaction[]>(
      `${candidate.reactionsPath}?content=eyes&per_page=100&page=${page}`,
      { allow404: true },
    );
    if (!reactions || reactions.length === 0) break;
    for (const reaction of reactions) {
      if (reaction.content !== "eyes") continue;
      if (normalizeLogin(reaction.user?.login) !== bot) continue;
      const at = Date.parse(reaction.created_at);
      if (Number.isFinite(at) && !times.includes(at)) times.push(at);
    }
    if (reactions.length < 100) break;
  }
  return times.sort((a, b) => a - b);
}

async function guessAssociation(candidates: Candidate[]): Promise<string | null> {
  const recent = [...candidates].sort((a, b) => b.eventAt - a.eventAt).slice(0, 5);
  for (const candidate of recent) {
    const path =
      candidate.kind === "issue_comment"
        ? `/repos/${candidate.repo}/issues/comments/${candidate.commentId}`
        : candidate.kind === "review_comment"
          ? `/repos/${candidate.repo}/pulls/comments/${candidate.commentId}`
          : `/repos/${candidate.repo}/issues/${candidate.number}`;
    try {
      const data = await api<{ author_association?: string }>(path, { allow404: true });
      if (data?.author_association) return data.author_association;
    } catch {
      // Fall through to the next candidate; the cap then falls back to default.
    }
  }
  return null;
}

function resolveCap(
  association: string | null,
  opts: Options,
  login: string,
): { cap: number | null; reason: string } {
  if (opts.forceCap !== undefined) {
    return { cap: opts.forceCap, reason: "forced by --cap" };
  }
  if (opts.unlimited.has(login)) {
    return { cap: null, reason: "ROBOMP_RATE_LIMIT_UNLIMITED" };
  }
  const assoc = (association ?? "").toUpperCase();
  if (assoc === "OWNER" || assoc === "MEMBER" || assoc === "COLLABORATOR") {
    return { cap: null, reason: `association ${assoc} bypasses the limit` };
  }
  if (assoc === "CONTRIBUTOR") {
    return { cap: opts.contributorCap, reason: "association CONTRIBUTOR" };
  }
  return { cap: opts.defaultCap, reason: assoc ? `association ${assoc}` : "default tier" };
}

let cachedAssociation: string | null | undefined;
let resolvedLogin: string | undefined;

async function collect(opts: Options): Promise<Report> {
  if (!resolvedLogin) {
    if (opts.user) {
      resolvedLogin = opts.user;
    } else {
      if (!authToken) {
        fail("cannot determine your GitHub login: pass --user or authenticate with `gh auth login`/GITHUB_TOKEN");
      }
      const me = await api<{ login: string }>("/user");
      if (!me?.login) fail("GitHub /user returned no login");
      resolvedLogin = me.login;
    }
  }
  opts.user = resolvedLogin;
  const user = resolvedLogin;
  const loginNorm = normalizeLogin(user);
  const repoSet = new Set(opts.repos.map((repo) => repo.toLowerCase()));
  const now = Date.now();
  const lookbackMs = opts.windowMs * 2 + 300_000;

  const events = await fetchUserEvents(user, now - lookbackMs);
  const allCandidates: Candidate[] = [];
  const seen = new Set<string>();
  for (const event of events) {
    const candidate = toCandidate(event, opts, repoSet);
    if (!candidate || seen.has(candidate.id)) continue;
    seen.add(candidate.id);
    allCandidates.push(candidate);
  }
  allCandidates.sort((a, b) => a.eventAt - b.eventAt);

  let association: string | null = null;
  if (opts.forceCap === undefined) {
    if (cachedAssociation !== undefined && cachedAssociation !== null) {
      association = cachedAssociation;
    } else {
      association = await guessAssociation(allCandidates);
      cachedAssociation = association;
    }
  }
  const { cap, reason: capReason } = resolveCap(association, opts, loginNorm);

  const relevant = allCandidates.filter((candidate) => candidate.eventAt >= now - opts.windowMs - 120_000);
  const bySubject = new Map<string, Candidate[]>();
  for (const candidate of allCandidates) {
    const group = bySubject.get(candidate.reactionsPath);
    if (group) group.push(candidate);
    else bySubject.set(candidate.reactionsPath, [candidate]);
  }

  const eyesTimesBySubject = new Map<string, number[]>();
  const loadSubjectEyes = async (subject: string): Promise<number[]> => {
    const cached = eyesTimesBySubject.get(subject);
    if (cached) return cached;
    const group = bySubject.get(subject);
    if (!group || group.length === 0) return [];
    const times = await fetchBotEyesTimes(group[0]!, opts.bot);
    eyesTimesBySubject.set(subject, times);
    return times;
  };

  // A subject (issue, PR or comment) carries at most one 👀 from the bot.
  // Attribute each reaction timestamp to the latest candidate on that subject
  // at or before it, so a later reopen's fresh 👀 cannot also mark an earlier
  // rejected open on the same issue.
  const assignedReaction = new Map<string, number>();
  const processedSubjects = new Set<string>();
  const processSubject = async (subject: string): Promise<void> => {
    if (processedSubjects.has(subject)) return;
    processedSubjects.add(subject);
    const group = [...(bySubject.get(subject) ?? [])].sort((a, b) => a.eventAt - b.eventAt);
    if (group.length === 0) return;
    const times = await loadSubjectEyes(subject);
    for (const reactionAt of times) {
      let target: Candidate | null = null;
      for (const candidate of group) {
        if (assignedReaction.has(candidate.id)) continue;
        if (candidate.eventAt > reactionAt + REACTION_MATCH_TOLERANCE_MS) continue;
        if (!target || candidate.eventAt > target.eventAt) target = candidate;
      }
      if (target) assignedReaction.set(target.id, reactionAt);
    }
  };

  for (const candidate of relevant) {
    await processSubject(candidate.reactionsPath);
  }

  const acceptedByCandidate = new Map<string, { at: number; via: Accepted["via"] }>();
  const staleReopens = relevant.filter((candidate) => {
    if (assignedReaction.has(candidate.id)) return false;
    if (candidate.kind !== "issue" || candidate.action !== "reopened") return false;
    const times = eyesTimesBySubject.get(candidate.reactionsPath) ?? [];
    return times.some((at) => at < candidate.eventAt + REACTION_MATCH_TOLERANCE_MS);
  });

  if (staleReopens.length === 0) {
    for (const candidate of relevant) {
      const reactionAt = assignedReaction.get(candidate.id);
      if (reactionAt !== undefined) {
        acceptedByCandidate.set(candidate.id, { at: reactionAt, via: "reaction" });
      }
    }
  } else {
    // GitHub reactions are idempotent: reopening an issue that already carries
    // roboomp's 👀 adds no fresh reaction. Replay the sliding window over the
    // chronological candidates, treating an attributed 👀 as confirmed
    // admission and a prior 👀 on a reopened issue as admission only if the
    // window had room.
    for (const candidate of allCandidates) {
      await processSubject(candidate.reactionsPath);
    }
    const acceptedTimes: number[] = [];
    for (const candidate of allCandidates) {
      const reactionAt = assignedReaction.get(candidate.id);
      if (reactionAt !== undefined) {
        acceptedTimes.push(reactionAt);
        acceptedByCandidate.set(candidate.id, { at: reactionAt, via: "reaction" });
        continue;
      }
      if (candidate.kind !== "issue" || candidate.action !== "reopened") continue;
      const times = eyesTimesBySubject.get(candidate.reactionsPath) ?? [];
      const hadPriorEyes = times.some((at) => at < candidate.eventAt + REACTION_MATCH_TOLERANCE_MS);
      if (!hadPriorEyes) continue;
      const inWindow = acceptedTimes.filter((at) => at > candidate.eventAt - opts.windowMs).length;
      if (cap === null || inWindow < cap) {
        const at = candidate.eventAt + 2_000; // receipt lags the GitHub event by a second or two
        acceptedTimes.push(at);
        acceptedByCandidate.set(candidate.id, { at, via: "reopen-simulation" });
      }
    }
  }

  const accepted: Accepted[] = [];
  for (const candidate of relevant) {
    const entry = acceptedByCandidate.get(candidate.id);
    if (!entry) continue;
    const expiresAt = entry.at + opts.windowMs;
    if (expiresAt <= now) continue;
    accepted.push({ candidate, at: entry.at, expiresAt, via: entry.via });
  }
  accepted.sort((a, b) => a.at - b.at);

  const used = accepted.length;
  const remaining = cap === null ? null : Math.max(0, cap - used);
  const nextRenewalAt = accepted.length > 0 ? Math.min(...accepted.map((item) => item.expiresAt)) : null;
  const nextSlotAt = cap === null ? null : remaining! > 0 ? now : nextRenewalAt;

  const latestAcceptedAtBySubject = new Map<string, number>();
  for (const candidate of allCandidates) {
    if (!acceptedByCandidate.has(candidate.id)) continue;
    const previous = latestAcceptedAtBySubject.get(candidate.reactionsPath) ?? -Infinity;
    if (candidate.eventAt > previous) latestAcceptedAtBySubject.set(candidate.reactionsPath, candidate.eventAt);
  }
  const unacknowledged = relevant
    .filter(
      (candidate) =>
        candidate.eventAt >= now - opts.windowMs &&
        !acceptedByCandidate.has(candidate.id) &&
        candidate.eventAt >= (latestAcceptedAtBySubject.get(candidate.reactionsPath) ?? -Infinity),
    )
    .sort((a, b) => b.eventAt - a.eventAt);

  const iso = (ms: number): string => new Date(ms).toISOString();

  return {
    user,
    bot: opts.bot,
    repos: opts.repos,
    association,
    cap,
    capReason,
    windowSeconds: opts.windowMs / 1000,
    now: iso(now),
    used,
    remaining,
    nextRenewalAt: nextRenewalAt === null ? null : iso(nextRenewalAt),
    nextSlotAt: nextSlotAt === null ? null : iso(nextSlotAt),
    accepted: accepted.map((item) => ({
      at: iso(item.at),
      expiresAt: iso(item.expiresAt),
      kind: item.candidate.kind,
      label: item.candidate.label,
      repo: item.candidate.repo,
      number: item.candidate.number,
      url: item.candidate.url,
      via: item.via,
    })),
    unacknowledged: unacknowledged.map((candidate) => ({
      at: iso(candidate.eventAt),
      kind: candidate.kind,
      label: candidate.label,
      repo: candidate.repo,
      number: candidate.number,
      url: candidate.url,
    })),
  };
}

function shortClock(iso: string): string {
  return `${iso.slice(11, 19)}Z`;
}

function formatDuration(ms: number): string {
  if (ms <= 0) return "0s";
  const total = Math.ceil(ms / 1000);
  const hours = Math.floor(total / 3600);
  const minutes = Math.floor((total % 3600) / 60);
  const seconds = total % 60;
  const parts: string[] = [];
  if (hours) parts.push(`${hours}h`);
  if (minutes) parts.push(`${minutes}m`);
  if (!hours && (seconds || !minutes)) parts.push(`${seconds}s`);
  return parts.join(" ");
}

function delay(ms: number): Promise<void> {
  const { promise, resolve } = Promise.withResolvers<void>();
  setTimeout(resolve, ms);
  return promise;
}

function submissionRows(report: Report): SubmissionRow[] {
  const rows: SubmissionRow[] = [
    ...report.accepted.map((item) => ({
      id: `${"accepted" as const}:${item.at}:${item.repo}#${item.number}:${item.kind}`,
      status: "accepted" as const,
      kind: item.kind,
      label: item.label,
      repo: item.repo,
      number: item.number,
      at: item.at,
      expiresAt: item.expiresAt,
      via: item.via,
      url: item.url,
    })),
    ...report.unacknowledged.map((item) => ({
      id: `${"unacknowledged" as const}:${item.at}:${item.repo}#${item.number}:${item.kind}`,
      status: "unacknowledged" as const,
      kind: item.kind,
      label: item.label,
      repo: item.repo,
      number: item.number,
      at: item.at,
      expiresAt: null,
      via: null,
      url: item.url,
    })),
  ];
  rows.sort((a, b) => Date.parse(b.at) - Date.parse(a.at));
  return rows;
}

function remainingTone(report: Report): Tone {
  if (report.cap === null) return "neutral";
  if (report.remaining === 0) return "error";
  if (report.remaining !== null && report.remaining <= 1) return "warning";
  return "success";
}

function remainingLabel(report: Report): string {
  if (report.cap === null) return "Unlimited";
  if (report.remaining === 0) return "Rate limited";
  return `${report.remaining ?? 0} remaining`;
}

function expiringSoon(row: SubmissionRow, now: number): boolean {
  if (!row.expiresAt) return false;
  return Date.parse(row.expiresAt) - now <= 5 * 60_000;
}

function tableRowTone(row: SubmissionRow, now: number): Tone {
  if (row.status === "unacknowledged") return "muted";
  return expiringSoon(row, now) ? "warning" : "success";
}

function headRow(
  report: Report,
  state: UiState,
  interactive: boolean,
  onRefresh?: () => void,
) {
  return (
    <row key="head" justify="between" align="center">
      <text key="title">
        <span s="title">RobOMP quota</span>
        <span s="muted">
          {`   @${report.user} · ${report.repos.join(", ")} · updated ${shortClock(report.now)}`}
        </span>
      </text>
      <row key="end" gap="sm" align="center">
        {state.refreshing ? <spinner key="spin" style="dots" tone="accent" /> : null}
        <badge key="status" tone={remainingTone(report)}>
          {remainingLabel(report)}
        </badge>
        {interactive && onRefresh ? (
          <button
            key="refresh"
            icon="redo"
            keys={["r"]}
            busy={state.refreshing}
            onClick={() => onRefresh()}
          >
            Refresh
          </button>
        ) : null}
      </row>
    </row>
  );
}

function statsStrip(report: Report) {
  const now = Date.parse(report.now);
  const cap = report.cap;
  const remaining = report.remaining;
  let nextValue = "Always";
  let nextSub = "limit bypassed";
  if (cap !== null) {
    if (remaining !== null && remaining > 0) {
      nextValue = "Now";
      nextSub = report.nextRenewalAt
        ? `earliest expiry ${shortClock(report.nextRenewalAt)} (in ${formatDuration(Date.parse(report.nextRenewalAt) - now)})`
        : "no active submissions";
    } else if (report.nextSlotAt) {
      nextValue = shortClock(report.nextSlotAt);
      nextSub = `in ${formatDuration(Date.parse(report.nextSlotAt) - now)}`;
    } else {
      nextValue = "—";
      nextSub = "window full";
    }
  }
  return (
    <stats
      key="stats"
      items={[
        {
          label: "Remaining",
          value: cap === null ? "∞" : String(remaining ?? 0),
          sub: cap === null ? "unlimited" : `of ${cap} · ${report.capReason}`,
          tone: remainingTone(report),
        },
        {
          label: "Used",
          value: cap === null ? String(report.used) : `${report.used} / ${cap}`,
          sub: `window ${report.windowSeconds}s`,
        },
        {
          label: "Next slot",
          value: nextValue,
          sub: nextSub,
          tone: cap !== null && remaining === 0 ? "pending" : "neutral",
        },
        {
          label: "Window",
          value: `${report.windowSeconds}s`,
          sub: report.association ? `association ${report.association}` : report.capReason,
        },
      ]}
    />
  );
}

function submissionsTable(
  report: Report,
  selectedId: string | null,
  onSelect?: (id: string) => void,
) {
  const now = Date.parse(report.now);
  const rows = submissionRows(report);
  const cols: TableCol[] = [
    { id: "event", head: "Event", grow: 1, priority: 9 },
    { id: "issue", head: "Issue", mono: true, truncate: "middle", priority: 7 },
    { id: "status", head: "Status", priority: 8 },
    { id: "at", head: "Submitted", align: "end", mono: true, priority: 6 },
    { id: "expires", head: "Expires", align: "end", mono: true, priority: 5 },
  ];
  const tableRows: TableRow[] = rows.map((row) => {
    const tone = tableRowTone(row, now);
    const status = row.status === "accepted" ? "Accepted" : "No reaction";
    return {
      id: row.id,
      title: row.url,
      cells: {
        event: { text: row.label, dot: tone },
        issue: `${row.repo}#${row.number}`,
        status: { badge: { text: status, tone } },
        at: shortClock(row.at),
        expires: row.expiresAt ? shortClock(row.expiresAt) : "—",
      },
    };
  });
  return (
    <table
      key="table"
      selectable={onSelect !== undefined}
      selected={selectedId ?? undefined}
      empty="No submissions in the current window."
      cols={cols}
      rows={tableRows}
      onSelect={onSelect ? (event) => onSelect(String(event.item ?? "")) : undefined}
    />
  );
}

function detailCard(row: SubmissionRow | undefined, now: number) {
  if (!row) return null;
  const accepted = row.status === "accepted";
  const tone = tableRowTone(row, now);
  const items: KvItem[] = [
    { k: "Repo", v: [span(row.repo, "mono")] },
    { k: "Event", v: row.label },
    { k: "Submitted", v: [span(`${shortClock(row.at)} UTC`, "mono")] },
  ];
  if (accepted && row.expiresAt) {
    const ttl = Date.parse(row.expiresAt) - now;
    items.push({
      k: "Expires",
      v: [span(`${shortClock(row.expiresAt)} UTC`, "mono"), span(`   in ${formatDuration(ttl)}`, "muted")],
    });
    items.push({
      k: "Evidence",
      v: row.via === "reaction" ? [span("👀 reaction", "success")] : [span("reopen simulation", "pending")],
    });
  } else {
    items.push({ k: "Evidence", v: [span("No fresh 👀 observed", "muted")] });
  }
  items.push({ k: "Link", v: [span(row.url, "link", { href: row.url })] });

  let note = "";
  if (!accepted) {
    note = "May have been rate-limited, not queued, or dropped after admission.";
  } else if (row.via === "reopen-simulation") {
    note = "Inferred by replaying roboomp's sliding window; GitHub reactions are idempotent so no fresh 👀 could appear.";
  }

  return (
    <card
      key="detail"
      head={`${row.repo}#${row.number}`}
      meta={row.label}
      min={{ w: "44ch" }}
      max={{ w: "56ch" }}
      end={
        <badge tone={tone}>
          {accepted ? (tone === "warning" ? "Expiring soon" : "Accepted") : "No reaction"}
        </badge>
      }
    >
      <kv key="kv" items={items} />
      {note ? (
        <text key="note">
          <span s="muted">{note}</span>
        </text>
      ) : null}
    </card>
  );
}

function reportMain(
  report: Report,
  state: UiState,
  interactive: boolean,
  stacked: boolean,
  callbacks: { onRefresh?: () => void; onSelect?: (id: string) => void } = {},
) {
  const now = Date.parse(report.now);
  const rows = submissionRows(report);
  const selected = rows.find((row) => row.id === state.selectedId) ?? rows[0];
  const selectedId = selected?.id ?? null;
  const table = submissionsTable(report, selectedId, callbacks.onSelect);
  const detail = detailCard(selected, now);
  const body = stacked ? (
    <col key="body" gap="md">
      {table}
      {detail}
    </col>
  ) : (
    <row key="body" gap="lg" align="stretch">
      <col key="list" grow={1} basis={0}>
        {table}
      </col>
      {detail}
    </row>
  );
  return (
    <col gap="md">
      {headRow(report, state, interactive, callbacks.onRefresh)}
      {statsStrip(report)}
      <text key="scope">
        <span s="muted">
          Reconstructed from public events and roboomp&apos;s 👀 reactions; silent post-admission drops are not observable.
        </span>
      </text>
      {body}
    </col>
  );
}

function legendView(state: UiState) {
  return (
    <row key="legend" justify="between" align="center">
      <text key="keys">
        <span s="key">↑↓</span>
        <span s="muted"> move   </span>
        <span s="key">r</span>
        <span s="muted"> refresh   </span>
        <span s="key">q</span>
        <span s="muted"> quit</span>
      </text>
      {state.error ? (
        <text key="note">
          <span s="error">{`Refresh failed: ${state.error}`}</span>
        </text>
      ) : null}
    </row>
  );
}

function loadingView(opts: Options) {
  return (
    <col gap="md">
      <row key="head" justify="between" align="center">
        <text key="title">
          <span s="title">RobOMP quota</span>
          <span s="muted">{`   ${opts.repos.join(", ")} · loading…`}</span>
        </text>
      </row>
      <skeleton key="stats" shape="card" tiles={4} />
      <skeleton key="rows" shape="rows" rows={6} />
    </col>
  );
}

function errorView(message: string, onRetry: () => void) {
  return (
    <col gap="md">
      <row key="head" justify="between" align="center">
        <text key="title">
          <span s="title">RobOMP quota</span>
          <span s="muted">   quota unavailable</span>
        </text>
      </row>
      <card key="error" tone="error" head="Couldn't fetch quota" meta="GitHub API">
        <text key="msg">
          <span s="error">{message}</span>
        </text>
        <row key="actions">
          <button key="retry" variant="primary" icon="redo" keys={["r"]} onClick={onRetry}>
            Retry
          </button>
        </row>
      </card>
    </col>
  );
}

async function watchPlain(opts: Options): Promise<void> {
  for (;;) {
    try {
      const report = await collect(opts);
      const state: UiState = { report, selectedId: null, refreshing: false, error: null };
      const text = plain(reportMain(report, state, false, true), process.stdout.columns ?? 100);
      if (process.stdout.isTTY) process.stdout.write("\x1b[2J\x1b[H");
      console.log(text);
    } catch (error) {
      console.error(`roboomp-quota: ${error instanceof Error ? error.message : String(error)}`);
    }
    console.log(`\n(polling every ${opts.intervalSec}s · Ctrl-C to stop)`);
    await delay(opts.intervalSec * 1000);
  }
}

async function watchTern(opts: Options, session: Session): Promise<void> {
  const state: UiState = { report: null, selectedId: null, refreshing: false, error: null };
  let closed = false;
  const surface = session.open({
    mode: "screen",
    title: "RobOMP quota",
    font: "sans",
    closable: true,
  });

  function draw(): void {
    if (closed) return;
    if (!state.report) {
      const main = state.error
        ? errorView(state.error, () => void refresh())
        : loadingView(opts);
      surface.render({ main, dock: legendView(state) });
      return;
    }
    surface.render({
      main: reportMain(state.report, state, true, false, {
        onRefresh: () => void refresh(),
        onSelect: (id) => {
          state.selectedId = id;
          draw();
        },
      }),
      dock: legendView(state),
    });
  }

  async function refresh(): Promise<void> {
    if (state.refreshing) return;
    state.refreshing = true;
    state.error = null;
    draw();
    try {
      const report = await collect(opts);
      state.report = report;
      const rows = submissionRows(report);
      if (!state.selectedId || !rows.some((row) => row.id === state.selectedId)) {
        state.selectedId = rows[0]?.id ?? null;
      }
    } catch (error) {
      state.error = error instanceof Error ? error.message : String(error);
    } finally {
      state.refreshing = false;
      draw();
    }
  }

  draw();
  void refresh();
  const timer = setInterval(() => void refresh(), opts.intervalSec * 1000);

  for await (const input of session) {
    if (input.type !== "key") continue;
    const key: Key = input.key;
    if ((key.ctrl && key.name === "c") || key.name === "q" || key.name === "escape") break;
    if (key.name === "r") {
      void refresh();
      continue;
    }
    if (!state.report) continue;
    const rows = submissionRows(state.report);
    if (rows.length === 0) continue;
    const at = rows.findIndex((row) => row.id === state.selectedId);
    if (key.name === "down" || key.name === "j") {
      const next = rows[Math.min(rows.length - 1, Math.max(0, at + 1))];
      if (next) {
        state.selectedId = next.id;
        draw();
      }
    } else if (key.name === "up" || key.name === "k") {
      const next = rows[Math.max(0, Math.min(rows.length - 1, at - 1))];
      if (next) {
        state.selectedId = next.id;
        draw();
      }
    }
  }

  closed = true;
  clearInterval(timer);
  await session.close();
}

async function main(): Promise<void> {
  const opts = parseArgs(process.argv.slice(2));
  authToken = resolveToken();

  if (opts.json) {
    if (opts.watch) {
      for (;;) {
        try {
          console.log(JSON.stringify(await collect(opts), null, 2));
        } catch (error) {
          console.error(`roboomp-quota: ${error instanceof Error ? error.message : String(error)}`);
        }
        await delay(opts.intervalSec * 1000);
      }
    }
    try {
      console.log(JSON.stringify(await collect(opts), null, 2));
    } catch (error) {
      console.error(`roboomp-quota: ${error instanceof Error ? error.message : String(error)}`);
      process.exit(1);
    }
    return;
  }

  if (!opts.watch) {
    try {
      const report = await collect(opts);
      const state: UiState = { report, selectedId: null, refreshing: false, error: null };
      await print(reportMain(report, state, false, true), { font: "sans" });
    } catch (error) {
      console.error(`roboomp-quota: ${error instanceof Error ? error.message : String(error)}`);
      process.exit(1);
    }
    return;
  }

  const session = await connect({ app: "roboomp-quota" });
  if (!session) {
    await watchPlain(opts);
    return;
  }
  await watchTern(opts, session);
}

await main();
