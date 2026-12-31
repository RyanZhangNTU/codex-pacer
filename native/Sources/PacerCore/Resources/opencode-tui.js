// Codex Pacer's optional TUI companion. It runs inside the OpenCode terminal
// client and publishes only its process id and which session tabs it shows.
// Pacer resolves the process's parent terminal application to bring that
// window back. Nothing about the conversation or its contents is written.
//
// Owned by Pacer; edit together with OpenCodeProgressPlugin.

import { mkdirSync, renameSync, unlinkSync, writeFileSync } from "node:fs"
import { homedir } from "node:os"
import { dirname, join } from "node:path"

function dataHome() {
  if (process.env.OPENCODE_DB) return dirname(process.env.OPENCODE_DB)
  const base = process.env.XDG_DATA_HOME || join(homedir(), ".local", "share")
  return join(base, "opencode")
}

function validSession(value) {
  return typeof value === "string" && value.length > 3 && value.length <= 256 && value.startsWith("ses") && !value.includes("..")
    && /^[A-Za-z0-9._-]+$/.test(value)
}

export default {
  id: "codex-pacer.tui",

  setup(context) {
    let directory = ""
    try {
      directory = join(dataHome(), "pacer", "opencode", "clients")
      mkdirSync(directory, { recursive: true, mode: 0o700 })
    } catch {
      return
    }
    const file = join(directory, `tui-${process.pid}.json`)
    const temp = join(directory, `.tui-${process.pid}-${Date.now().toString(36)}.tmp`)
    let disposed = false
    let last = ""

    const current = () => {
      const sessions = new Set()
      let active = null
      try {
        const route = context.ui && context.ui.router && typeof context.ui.router.current === "function" ? context.ui.router.current() : null
        if (route && route.type === "session" && validSession(route.sessionID)) {
          active = route.sessionID
          sessions.add(route.sessionID)
        }
      } catch {}
      try {
        const tabs = context.ui && context.ui.tabs && typeof context.ui.tabs.list === "function" ? context.ui.tabs.list() : []
        if (Array.isArray(tabs)) {
          for (const tab of tabs) {
            if (!tab || !validSession(tab.sessionID)) continue
            sessions.add(tab.sessionID)
            if (tab.active && active === null) active = tab.sessionID
          }
        }
      } catch {}
      return { active, sessions: Array.from(sessions).sort() }
    }

    const publish = () => {
      if (disposed) return
      try {
        const state = current()
        const signature = `${state.active || ""}|${state.sessions.join(",")}`
        const record = JSON.stringify({
          v: 1, pid: process.pid, ppid: process.ppid, active: state.active, sessions: state.sessions, updatedAt: Date.now(),
        })
        // Heartbeat freshness matters even when the selected session did not change.
        last = signature
        writeFileSync(temp, record + "\n", { mode: 0o600 })
        try {
          renameSync(temp, file)
        } catch {
          try { unlinkSync(file) } catch {}
          renameSync(temp, file)
        }
      } catch {}
    }

    publish()
    const timer = setInterval(publish, 500)
    if (typeof timer.unref === "function") timer.unref()
    return () => {
      disposed = true
      clearInterval(timer)
      try { unlinkSync(file) } catch {}
      try { unlinkSync(temp) } catch {}
    }
  },
}
