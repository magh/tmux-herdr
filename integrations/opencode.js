// tmux-herdr: reports OpenCode's working/waiting/idle status and context usage to the tmux sidebar.
// Installed by tmux-herdr's install-agent-hooks.sh; reinstalling overwrites it.

import { spawnSync } from "node:child_process"

const AGENT_STATE = "@AGENT_STATE@"

export const TmuxHerdr = async ({ client } = {}) => {
  if (!process.env.TMUX_PANE) {
    return {}
  }

  // Sessions (including subagent sessions) that are busy, and permission or
  // question requests that are waiting for the user.
  const busy = new Set()
  const pending = new Set()
  const subagents = new Set()
  const modelLimits = new Map()
  const sessionLimits = new Map()
  let providersLoaded = false
  let last
  let lastCtx = ""

  const report = (state) => {
    if (state === last) {
      return
    }
    last = state
    spawnSync(AGENT_STATE, [state], { stdio: "ignore", timeout: 5000 })
  }

  const reportContext = (pct) => {
    const next = pct === "" ? "" : String(Math.max(0, Math.min(100, Math.round(pct))))
    if (next === lastCtx) {
      return
    }
    lastCtx = next
    spawnSync(AGENT_STATE, ["context", next || "clear"], { stdio: "ignore", timeout: 5000 })
  }

  const publish = () => report(pending.size ? "waiting" : busy.size ? "working" : "idle")

  const loadProviderLimits = async () => {
    if (providersLoaded || typeof client?.config?.providers !== "function") {
      return
    }
    providersLoaded = true
    try {
      const res = await client.config.providers()
      const providers = res?.data?.providers ?? res?.providers ?? []
      for (const provider of providers) {
        const models = provider?.models
        if (!models || typeof models !== "object") continue
        for (const [modelID, model] of Object.entries(models)) {
          const limit = model?.limit?.context
          if (typeof limit === "number" && limit > 0) {
            modelLimits.set(`${provider.id}/${modelID}`, limit)
          }
        }
      }
    } catch {
      // Best-effort lookup; chat.params also populates limits on each request.
    }
  }

  const resolveContextLimit = async (msg) => {
    const key = msg.providerID && msg.modelID ? `${msg.providerID}/${msg.modelID}` : ""
    if (key && modelLimits.has(key)) {
      return modelLimits.get(key)
    }
    if (msg.sessionID && sessionLimits.has(msg.sessionID)) {
      return sessionLimits.get(msg.sessionID)
    }
    if (key) {
      await loadProviderLimits()
      if (modelLimits.has(key)) {
        return modelLimits.get(key)
      }
    }
    return 0
  }

  report("idle")
  process.on("exit", () => report("clear"))

  return {
    "chat.params": async (input) => {
      const limit = input?.model?.limit?.context
      if (typeof limit !== "number" || limit <= 0) {
        return
      }
      const providerID = input.model?.providerID ?? input.provider?.id
      const modelID = input.model?.modelID ?? input.model?.id
      if (providerID && modelID) {
        modelLimits.set(`${providerID}/${modelID}`, limit)
      }
      if (input.sessionID) {
        sessionLimits.set(input.sessionID, limit)
      }
    },
    event: async ({ event }) => {
      const p = event.properties ?? {}
      switch (event.type) {
        case "session.created":
        case "session.updated":
          if (p.info?.id && p.info?.parentID) {
            subagents.add(p.info.id)
          }
          return
        case "session.status":
          if (p.status?.type === "idle") {
            busy.delete(p.sessionID)
          } else {
            busy.add(p.sessionID)
          }
          break
        case "session.idle":
          busy.delete(p.sessionID)
          break
        case "session.deleted": {
          const id = p.info?.id
          busy.delete(id)
          subagents.delete(id)
          sessionLimits.delete(id)
          break
        }
        case "permission.asked":
        case "permission.updated":
        case "question.asked":
          pending.add(p.id)
          break
        case "permission.replied":
        case "question.replied":
        case "question.rejected":
          pending.delete(p.requestID ?? p.permissionID)
          break
        case "message.updated": {
          const msg = p.info
          if (msg?.role !== "assistant" || !msg.tokens || subagents.has(msg.sessionID)) {
            return
          }
          const t = msg.tokens
          const used =
            (t.input || 0) +
            (t.output || 0) +
            (t.reasoning || 0) +
            (t.cache?.read || 0) +
            (t.cache?.write || 0)
          if (used <= 0) {
            return
          }
          const limit = await resolveContextLimit(msg)
          if (limit > 0) {
            reportContext((used / limit) * 100)
          }
          return
        }
        default:
          return
      }
      publish()
    },
  }
}
