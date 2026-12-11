# ⚡ FreeLLMServer

One-Click-Installer (Proxmox VE, LXC) für den **[Free-LLM Router](https://github.com/nejib1/Free-LLM)** (MIT, [free-llm.com/router](https://free-llm.com/router)).

Der Router legt **alle kostenlosen LLM-APIs hinter eine Adresse** – Gemini, Groq, OpenRouter, NVIDIA, Cohere, Cerebras und 60+ weitere. Ein Provider ist voll oder langsam? Der Router wechselt automatisch zum nächsten. Deine Tools sehen nie einen Fehler.

Am Ende hast du **einen Endpoint für deine Harnesses** (ZCode, OpenCode, Claude Code, Codex, Cursor …):

| | |
|---|---|
| OpenAI-API | `http://<CT-IP>:4000/v1` |
| Anthropic-API | `http://<CT-IP>:4000` (für Claude Code) |
| API-Key | der **Router-Key** aus der Installations-Summary |
| Modell | `auto`, `auto:coding`, `auto:smart`, `auto:fast`, `auto:long`, `auto:vision`, `auto:reasoning` – oder ein konkretes Modell |

Der Router spricht außerdem `/v1/responses` (Codex), `/v1/embeddings`, Ollama (`/api/chat` …) und MCP (`/mcp`). Ein Dashboard mit Key-Verwaltung, Playground und Live-Aktivität liegt auf `http://<CT-IP>:4000/`.

## Installation

Auf dem Proxmox-Host als root:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FreeLLMServer/main/install/freellm.sh)"
```

Das war's schon – **keine Keys im Terminal nötig**. Der Router startet ohne Keys im **Gast-Modus** (wenige Modelle, eng limitiert). Die Provider-Keys trägst du danach bequem im Browser ein:

### Keys eintragen (empfohlen, über die UI)

1. Dashboard im Browser öffnen: `http://<CT-IP>:4000/`
2. **Router-Key eingeben** – er steht in der Installations-Summary (der Router verlangt ihn einmalig, das Dashboard merkt ihn sich dann).
3. Direkt zu den Keys springen: **`http://<CT-IP>:4000/#keys`**
4. Dort z. B. den Groq-, Gemini- und OpenRouter-Key einfügen. Jeder Key wird **sofort getestet** – ein Zahlendreher fällt direkt auf, statt erst beim ersten Chat.
5. Fertig. Ab dem ersten Key stehen dir alle Modelle des Providers zur Verfügung (mit 2–3 Keys sind es schon Dutzende).

Die Gratis-Keys selbst gibt es bei den Providern (je ~1 Minute, meist ohne Kreditkarte):

| Provider | Gratis-Key hier | (alternativ als Install-Flag) |

| Provider | Gratis-Key hier | Flag |
|---|---|---|
| Google AI Studio (Gemini) | https://aistudio.google.com/apikey | `--gemini-key` |
| Groq | https://console.groq.com/keys | `--groq-key` |
| OpenRouter (viele `:free`-Modelle) | https://openrouter.ai/settings/keys | `--openrouter-key` |
| Mistral | https://console.mistral.ai/api-keys | `--mistral-key` |
| Cerebras | https://cloud.cerebras.ai | `--cerebras-key` |
| Cohere | https://dashboard.cohere.com/api-keys | `--cohere-key` |
| NVIDIA NIM | https://build.nvidia.com | `--nvidia-key` |
| SambaNova | https://cloud.sambanova.ai | `--sambanova-key` |
| Together | https://api.together.xyz/settings/api-keys | `--together-key` |
| Cloudflare Workers AI | https://dash.cloudflare.com (Key + Account-ID nötig) | `--cloudflare-key` + `--cloudflare-account-id` |
| **Alle anderen** (Kilo, LLM7, Modi, …) | Katalog auf [free-llm.com](https://free-llm.com) | `--provider-key slug=WERT` (wiederholbar) |

Wer die Keys lieber gleich beim Install mitgibt (alternativ zur UI oben), kann das natürlich auch tun. Beispiel mit den drei wichtigsten Keys:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FreeLLMServer/main/install/freellm.sh)" --groq-key gsk_… --gemini-key AIza… --openrouter-key sk-or-…
```

Alternativ eine Env-Datei mitgeben (wird bevorzugt, Keys stehen dann nicht in der Shell-History):

```bash
# keys.env
GROQ_API_KEY=gsk_…
GEMINI_API_KEY=AIza…
OPENROUTER_API_KEY=sk-or-…
FREE_LLM_KEY_KILO_GATEWAY=…
```
```bash
… " --env-file /pfad/zu/keys.env
```
Erlaubt sind nur Schlüssel `*_API_KEY`, `FREE_LLM_*` und `CLOUDFLARE_ACCOUNT_ID`.

**Der Router-Key:** Der Router verlangt *immer* einen eigenen Key (auch im LAN) – er wird beim Install generiert und **in der Summary gedruckt**, oder du setzt ihn selbst mit `--router-key MEINKEY`. Genau dieser Key kommt in alle Harnesses. Er liegt im Container in `/etc/freellm/freellm.env` (0600). Provider-Keys speichert der Router verschlüsselt (AES-256-GCM) in `/var/lib/freellm/config.json` – sie tauchen nie im Log auf.

> ⚠ Der Endpoint liegt im LAN. Jeder mit dem Router-Key kann deine Gratis-Keys verbrauchen. Key wie ein Passwort behandeln.

## Harnesses anschließen

**ZCode / OpenCode / Codex / alles OpenAI-kompatible:**

- Base-URL: `http://<CT-IP>:4000/v1`
- API-Key: `<Router-Key aus der Summary>`
- Modell: `auto:coding`

OpenCode (`opencode.json`):

```json
{
  "provider": {
    "freellm": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Free-LLM Router (LAN)",
      "options": { "baseURL": "http://<CT-IP>:4000/v1", "apiKey": "<Router-Key>" },
      "models": { "auto:coding": { "name": "Auto Coding (Failover über alle Free-Provider)" } }
    }
  }
}
```
Danach mit `--model freellm/auto:coding` starten.

**Claude Code** (spricht Anthropic – der Router übersetzt):

```bash
export ANTHROPIC_BASE_URL=http://<CT-IP>:4000
export ANTHROPIC_AUTH_TOKEN=<Router-Key>
claude  # Modelle wie claude-sonnet… werden automatisch auf auto:coding gemappt
```

**Smoke-Test:**

```bash
curl http://<CT-IP>:4000/v1/chat/completions \
  -H "Authorization: Bearer <Router-Key>" -H 'Content-Type: application/json' \
  -d '{"model":"auto","messages":[{"role":"user","content":"Hallo!"}]}'
```

Die Anleitungen für Codex, Cursor, Cline, Continue, Aider usw. stehen auch im Dashboard unter **Connect** (der Router kennt sie alle).

## Tägliches Update

Zwei Ebenen, automatisch:

1. **Live-Katalog (alle paar Stunden):** Der Router lädt den Provider-/Modell-Katalog selbst von free-llm.com. Neue Gratis-Modelle sind noch am selben Tag da – ganz ohne Eingriff.
2. **Router-Version (täglich ~04:17 Uhr):** Ein systemd-Timer im Container (`freellm-update.timer`) holt das neueste `router-v*`-Release-Tag von GitHub. Vor dem Wechsel läuft ein Smoke-Test (neue Version kurz auf Loopback starten). Schlägt er fehl, bleibt die alte Version laufen. Schlägt erst der echte Start fehl, rollt das Skript automatisch zurück. Zu sehen im Journal und im Installer-Status.

Die Modi stellst du beim Install oder per `--update` um:

- `--update-mode auto` (Default): Code-Tags täglich ziehen (mit Smoke-Test + Rollback).
- `--update-mode data-only`: Timer aktualisiert nur den Katalog – der Router-Code bleibt auf der installierten Version (falls du kein Auto-Update von Code willst).

Manuelles Update jederzeit mit dem Einzeiler + `--update` (Keys und Router-Key bleiben erhalten). Mit `--router-tag router-vX.Y.Z` kannst du eine Version pinnen.

## Verwaltung

Alle Befehle exakt kopierbar (ersetze ggf. `<CT-IP>`):

```bash
# Status inkl. Router-Key, Providern und letztem Update-Lauf
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FreeLLMServer/main/install/freellm.sh)" --status

# Logs (Router + Update-Timer), optional Zeilenzahl
… " --logs 200

# Update (neue Keys einfach als Flags mitgeben)
… " --update --groq-key gsk_…

# Router-Key drehen
… " --update --router-key <NEUERKEY>

# Deinstallieren (Dienst + App + Keys weg, Container bleibt)
… " --uninstall --yes

# Komplett löschen inkl. Container
… " --uninstall --yes --purge
```

Container-Internes: `pct enter <CT-ID>` – Dienst `freellm`, Timer `freellm-update.timer`, Update-Skript `/opt/freellm/update.sh`, Zustand `/var/lib/freellm/installer-state.json`, Log des Setups `/var/log/freellm-setup.log`.

Weitere Optionen (`--id`, `--port`, `--memory`, `--ip`, …): einfach `--help` anhängen.

## Wie es gebaut ist

- **LXC:** Debian 13, unprivilegiert, `nesting=1`, `onboot=1`. Template wird arch-bewusst gewählt (amd64/arm64-Host → passendes Template), dazu Start- und DNS-Prüfung wie bei allen Installern der Familie.
- **Im Container:** Node.js (apt) + Git-Klon von `nejib1/Free-LLM` nach `/opt/freellm/repo`; die Laufzeit-App (`app/`) wird daraus auf das neueste `router-v*`-Tag gestaged. Der Router selbst hat **null Dependencies** und braucht keinen Build – `node router/bin/free-llm.js start` genügt.
- **systemd:** `freellm.service` (User `freellm`, gehärtet, schreibt nur nach `/var/lib/freellm`), `freellm-update.service` + `.timer`.
- **Keys:** Installer-Flags/Env-Datei → `/etc/freellm/freellm.env` (0600, Mergen statt Überschreiben: ein `--update` ohne Keys löscht keine bestehenden). Der Router importiert die Env-Keys beim Start und speichert sie verschlüsselt.
- **Tests:** `harness/run.sh` (Mock-PVE: Install, Update auf gestopptem CT, Spawn-Fehler, Einzeiler-Formen, CT-Update-Skript inkl. Smoke-Fail-Rollback, Env-Datei, Uninstall) plus ShellCheck. Verifiziert gegen Upstream v1.6.2 (eigene Tests 112/112, Live-Smoke mit Health/401/200/Katalog-Update).

## Kredit

Der Router, der Katalog und die Daten kommen von [nejib1/Free-LLM](https://github.com/nejib1/Free-LLM) (MIT-Lizenz). Dieser Installer hostet ihn nur bequem in einem LXC. Sterne fürs Upstream-Projekt nicht vergessen: https://github.com/nejib1/Free-LLM
