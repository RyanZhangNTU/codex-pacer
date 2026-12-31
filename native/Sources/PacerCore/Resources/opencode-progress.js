// Codex Pacer's server plugin for OpenCode V2.
//
// It reports the agent's own progress estimate and keeps a small, append-only
// journal for Pacer. The journal holds routing identifiers, timestamps, stage
// counters and numeric usage only. It never writes prompts, replies, reasoning,
// tool arguments, file paths or titles. Pacer reads OpenCode's own records for
// task metadata; this plugin only supplies what those records do not carry.
//
// This file is owned by Pacer. Edit it together with OpenCodeProgressPlugin and
// ProgressPromptTests.

import { appendFileSync, mkdirSync, unlinkSync } from "node:fs"
import { homedir } from "node:os"
import { dirname, join } from "node:path"

const PROGRESS_PROMPT = "The user turned on Pacer's progress ring and asks you to report your best estimate of how much of their current request is done with this tool: first, before or with your first other tool call, even if the estimate is still low; again whenever you make progress; and before you stop to wait for background work or for the user. Send each report in the same batch as your other tool calls. Always give a whole number from 0 to 100, and lower it if the work turns out larger. Skip replies that need no tools."
const ACK = "pacer-progress:accepted. Report again as soon as you make more progress."
const MAX_JOURNAL_BYTES = 8 * 1024 * 1024
const OUTPUT_FLUSH_MS = 120
const OUTPUT_FLUSH_CHARS = 512

function dataHome() {
  if (process.env.OPENCODE_DB) return dirname(process.env.OPENCODE_DB)
  const base = process.env.XDG_DATA_HOME || join(homedir(), ".local", "share")
  return join(base, "opencode")
}

function sessionOf(event) {
  const data = event && typeof event === "object" ? event.data : undefined
  if (!data || typeof data !== "object") return ""
  if (typeof data.sessionID === "string") return data.sessionID
  if (data.form && typeof data.form === "object" && typeof data.form.sessionID === "string") return data.form.sessionID
  return ""
}

function atOf(event) {
  const value = Number(event && event.created)
  return Number.isFinite(value) && value > 0 ? value : Date.now()
}

export default {
  id: "codex-pacer",

  async setup(ctx) {
    const directory = join(dataHome(), "pacer", "opencode")
    let createdDirectory = false
    try {
      mkdirSync(directory, { recursive: true, mode: 0o700 })
      createdDirectory = true
    } catch {
      // Without a journal Pacer still reads OpenCode's database. The tool can
      // still answer progress reports in memory.
    }

    const suffix = `${process.pid}-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 10)}`
    let journal = join(directory, `journal-${suffix}.jsonl`)
    let journalBytes = 0
    let writeFailed = false
    let sequence = 0

    const append = (record) => {
      if (!createdDirectory) return
      try {
        const line = JSON.stringify({ v: 1, ...record, seq: ++sequence }) + "\n"
        appendFileSync(journal, line, { mode: 0o600 })
        journalBytes += Buffer.byteLength(line)
        if (journalBytes >= MAX_JOURNAL_BYTES) {
          journal = join(directory, `journal-${suffix}-${Date.now().toString(36)}.jsonl`)
          journalBytes = 0
        }
      } catch {
        // A full or read-only data directory must never break a model request.
        writeFailed = true
      }
    }

    const output = new Map()
    const models = new Map()
    let modelList
    let disposed = false

    const refreshModels = async () => {
      if (modelList) return modelList
      modelList = (async () => {
        try {
          const location = ctx.location && ctx.location.directory
          const result = await ctx.model.list(location ? { location: { directory: location } } : undefined)
          const list = Array.isArray(result?.data) ? result.data : Array.isArray(result) ? result : []
          for (const model of list) {
            const id = model && (model.id || model.modelID)
            const provider = model && model.providerID
            const limit = model && model.limit && Number(model.limit.context)
            if (typeof id === "string" && typeof provider === "string" && Number.isFinite(limit) && limit > 0) {
              models.set(`${provider}/${id}`, limit)
            }
          }
        } catch {
          // Model limits are optional: a failed lookup only hides the context ring.
        }
        return models
      })()
      return modelList
    }

    const limitFor = async (model) => {
      if (!model || typeof model.id !== "string" || typeof model.providerID !== "string") return null
      const known = models.get(`${model.providerID}/${model.id}`)
      if (Number.isFinite(known)) return known
      const refreshed = await refreshModels()
      const value = refreshed.get(`${model.providerID}/${model.id}`)
      return Number.isFinite(value) && value > 0 ? value : null
    }

    const stateFor = (sessionID) => {
      let value = output.get(sessionID)
      if (!value) {
        value = { base: 0, chars: 0, lastEmit: 0 }
        output.set(sessionID, value)
      }
      return value
    }

    const emitOutput = (sessionID, value, event, final) => {
      append({
        event: "output",
        id: `${event.id || "output"}#o`,
        session: sessionID,
        tokens: value.base + Math.floor(value.chars / 4),
        at: atOf(event),
        final: final === true,
      })
    }

    let registration
    try {
      registration = await ctx.tool.transform((editor) => {
        editor.add({
          name: "report_progress",
          description: PROGRESS_PROMPT,
          input: {
            type: "object",
            properties: {
              percent: { type: "integer", minimum: 0, maximum: 100, description: "Whole-number estimate from 0 to 100" },
            },
            required: ["percent"],
            additionalProperties: false,
          },
          execute: async (input, context) => {
            const percent = input && input.percent
            if (!Number.isInteger(percent) || percent < 0 || percent > 100) {
              throw new Error("percent must be a whole number from 0 to 100")
            }
            try {
              append({
                event: "progress",
                id: `${context && context.id ? context.id : "progress"}#p`,
                session: context && context.sessionID ? context.sessionID : "",
                message: context && context.messageID ? context.messageID : "",
                percent,
                at: Date.now(),
              })
            } catch {
              // Reporting to Pacer is best-effort.
            }
            return { content: ACK, metadata: { percent } }
          },
        })
      })
    } catch {
      // Older or differently configured hosts may refuse tool registration.
      // Event journalling still works.
    }

    const controller = new AbortController()
    const types = [
      "session.execution.started", "session.execution.succeeded", "session.execution.failed", "session.execution.interrupted",
      "session.idle", "session.deleted",
      "session.reasoning.delta", "session.text.delta",
      "session.step.started", "session.step.ended", "session.step.failed",
      "session.compaction.started", "session.compaction.ended", "session.compaction.failed",
      "permission.asked", "permission.replied",
      "form.created", "form.replied", "form.cancelled",
    ]

    const handle = async (event) => {
      if (disposed || !event || typeof event !== "object") return
      const type = event.type
      const data = event.data
      if (!data || typeof data !== "object") return
      const sessionID = sessionOf(event)
      const at = atOf(event)
      const id = typeof event.id === "string" ? event.id : undefined

      switch (type) {
        case "session.execution.started":
          if (sessionID) output.set(sessionID, { base: 0, chars: 0, lastEmit: 0 })
          append({ event: "execution.started", id, session: sessionID, at })
          return
        case "session.execution.succeeded":
        case "session.execution.failed":
        case "session.execution.interrupted":
          append({ event: type.slice("session.".length), id, session: sessionID, at })
          return
        case "session.idle":
          append({ event: "idle", id, session: sessionID, at })
          return
        case "session.deleted":
          append({ event: "deleted", id, session: sessionID, at })
          output.delete(sessionID)
          return
        case "session.reasoning.delta":
        case "session.text.delta": {
          if (!sessionID || typeof data.delta !== "string" || data.sessionID !== sessionID) return
          const value = stateFor(sessionID)
          value.chars += data.delta.length
          const now = Date.now()
          if (now - value.lastEmit >= OUTPUT_FLUSH_MS || value.chars >= OUTPUT_FLUSH_CHARS) {
            value.lastEmit = now
            emitOutput(sessionID, value, event, false)
          }
          return
        }
        case "session.step.started": {
          if (!sessionID) return
          const model = data.model && typeof data.model === "object" ? data.model : null
          const limit = await limitFor(model)
          if (disposed) return
          append({
            event: "step.started", id, session: sessionID, message: data.assistantMessageID || "", at,
            model: model ? { id: String(model.id || ""), providerID: String(model.providerID || ""), variant: model.variant ? String(model.variant) : "" } : null,
            limit,
          })
          return
        }
        case "session.step.ended": {
          if (!sessionID) return
          const tokens = data.tokens && typeof data.tokens === "object" ? data.tokens : null
          const value = stateFor(sessionID)
          const produced = tokens ? Number(tokens.output || 0) + Number(tokens.reasoning || 0) : 0
          value.base += Math.max(Math.floor(value.chars / 4), Number.isFinite(produced) ? produced : 0)
          value.chars = 0
          emitOutput(sessionID, value, event, true)
          append({
            event: "step.ended", id, session: sessionID, message: data.assistantMessageID || "", at,
            finish: typeof data.finish === "string" ? data.finish : "",
            cost: Number.isFinite(Number(data.cost)) ? Number(data.cost) : null,
            tokens: tokens ? {
              input: Number(tokens.input || 0), output: Number(tokens.output || 0), reasoning: Number(tokens.reasoning || 0),
              cacheRead: Number(tokens.cache && tokens.cache.read || 0), cacheWrite: Number(tokens.cache && tokens.cache.write || 0),
            } : null,
          })
          return
        }
        case "session.step.failed": {
          if (!sessionID) return
          const value = stateFor(sessionID)
          value.base += Math.floor(value.chars / 4)
          value.chars = 0
          emitOutput(sessionID, value, event, true)
          append({ event: "step.failed", id, session: sessionID, message: data.assistantMessageID || "", at })
          return
        }
        case "session.compaction.started":
          append({ event: "compaction.started", id, session: sessionID, at, reason: typeof data.reason === "string" ? data.reason : "" })
          return
        case "session.compaction.ended":
          append({ event: "compaction.ended", id, session: sessionID, at, reason: typeof data.reason === "string" ? data.reason : "" })
          return
        case "session.compaction.failed":
          append({ event: "compaction.failed", id, session: sessionID, at, reason: typeof data.reason === "string" ? data.reason : "" })
          return
        case "permission.asked":
          append({ event: "permission.asked", id: typeof data.id === "string" ? data.id : id, session: sessionID, at })
          return
        case "permission.replied":
          append({ event: "permission.replied", id: typeof data.requestID === "string" ? data.requestID : id, session: sessionID, at })
          return
        case "form.created": {
          const form = data.form && typeof data.form === "object" ? data.form : null
          if (!form || typeof form.id !== "string") return
          append({ event: "form.created", id: form.id, session: typeof form.sessionID === "string" ? form.sessionID : sessionID, at })
          return
        }
        case "form.replied":
        case "form.cancelled":
          if (typeof data.id !== "string") return
          append({ event: type === "form.replied" ? "form.replied" : "form.cancelled", id: data.id, session: sessionID, at })
          return
        default:
          return
      }
    }

    if (ctx.event && typeof ctx.event.subscribe === "function") {
      void (async () => {
        try {
          for await (const event of ctx.event.subscribe({ types, signal: controller.signal })) {
            if (disposed) break
            try { await handle(event) } catch { /* one malformed event must not stop the stream */ }
          }
        } catch {
          // The host closes the stream when the server stops or the plugin unloads.
        }
      })()
    }

    return async () => {
      disposed = true
      controller.abort()
      try { if (registration && typeof registration.dispose === "function") await registration.dispose() } catch {}
      if (!writeFailed && createdDirectory) {
        try { unlinkSync(journal) } catch {}
      }
    }
  },
}
