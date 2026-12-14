# JustCode per justOS, in justScript.
#
# Un assistente AI che lavora in una cartella: legge, cerca e scrive i file
# e avvia comandi, con il modello che preferisci (Gemini, Groq, OpenRouter,
# OpenAI o un server compatibile, come Ollama). Come l'app per il computer,
# ogni scrittura, modifica e comando aspetta il tuo permesso. La chiave
# resta su questo computer, in sys:/home/.just/code.json.

import http
import json
import fs
import os
import strumenti

let VERDE = "#00C853"
let CARTELLA = "sys:/home/.just"
let FILE = "sys:/home/.just/code.json"
let PASSI = 25
let FILE_CHAT = "sys:/home/.just/code-chat.json"
let MAX_CHAT = 30

let PROVIDER = [
    {"id": "gemini", "nome": "Google Gemini", "url": "https://generativelanguage.googleapis.com/v1beta/openai", "modelli": ["gemini-flash-latest", "gemini-pro-latest", "gemini-flash-lite-latest"], "chiave": "https://aistudio.google.com/apikey", "nota": "Chiave gratuita da Google AI Studio"},
    {"id": "groq", "nome": "Groq", "url": "https://api.groq.com/openai/v1", "modelli": ["openai/gpt-oss-120b", "llama-3.3-70b-versatile", "qwen/qwen3-32b"], "chiave": "https://console.groq.com/keys", "nota": "Modelli aperti, molto veloci, con un piano gratuito"},
    {"id": "openrouter", "nome": "OpenRouter", "url": "https://openrouter.ai/api/v1", "modelli": ["google/gemini-2.5-pro", "deepseek/deepseek-chat", "openai/gpt-4.1-mini"], "chiave": "https://openrouter.ai/keys", "nota": "Centinaia di modelli con una chiave sola"},
    {"id": "openai", "nome": "OpenAI", "url": "https://api.openai.com/v1", "modelli": ["gpt-4.1", "gpt-4.1-mini"], "chiave": "https://platform.openai.com/api-keys", "nota": "Chiave a pagamento"},
    {"id": "custom", "nome": "Server compatibile", "url": "http://localhost:11434/v1", "modelli": ["llama3.1"], "chiave": "", "nota": "Ollama, LM Studio, vLLM: l'indirizzo di /v1"}
]

let impostazioni = {"provider": "gemini", "chiave": "", "modello": "gemini-flash-latest", "url": "", "progetto": ""}

let pagina = "chat"
let progetto = ""
let domanda = ""
let errore = ""

# La conversazione per il modello (formato OpenAI) e quella da mostrare.
let messaggi = []
let righe = []
let passi = 0

# La chiamata che aspetta il permesso: {id, nome, argomenti}, e le altre
# dello stesso turno ancora da fare.
let in_attesa = nil
let coda = []
let sempre = false

# Le chat di prima, la più recente in cima: {titolo, progetto, messaggi,
# righe}; e quale di loro è quella aperta (-1: una nuova).
let archivio = []
let corrente = -1

# ------------------------------------------------------------ impostazioni

fn carica()
    match fs.read(FILE)
        Ok(t) =>
            match json.parse(t)
                Ok(v) =>
                    for k in keys(v)
                        impostazioni[k] = v[k]
                Err(e) => errore = ""
        Err(e) => errore = ""
    progetto = impostazioni["progetto"]
    if progetto == ""
        progetto = unwrap_or(os.env("HOME"), "sys:/home")
    if impostazioni["chiave"] == "" and impostazioni["provider"] != "custom"
        pagina = "impostazioni"

fn salva()
    impostazioni["progetto"] = progetto
    fs.mkdir(CARTELLA)
    match fs.write(FILE, json.stringify(impostazioni, 2))
        Ok(v) => errore = ""
        Err(e) => errore = "Non riesco a salvare le impostazioni: {e}"

fn provider()
    for p in PROVIDER
        if p["id"] == impostazioni["provider"]
            return p
    return PROVIDER[0]

fn scegli_provider(id)
    impostazioni["provider"] = id
    impostazioni["modello"] = provider()["modelli"][0]
    if id == "custom" and impostazioni["url"] == ""
        impostazioni["url"] = provider()["url"]

fn scegli_modello(m)
    impostazioni["modello"] = m

fn base_url()
    if impostazioni["provider"] == "custom" and trim(impostazioni["url"]) != ""
        let u = trim(impostazioni["url"])
        while ends_with(u, "/")
            u = slice(u, 0, len(u) - 1)
        return u
    return provider()["url"]

fn pronto()
    return impostazioni["chiave"] != "" or impostazioni["provider"] == "custom"

fn conferma()
    if not pronto()
        errore = "Incolla la chiave di {provider()["nome"]}."
        return
    salva()
    if errore == ""
        pagina = "chat"

fn vai(p)
    pagina = p
    errore = ""

# ------------------------------------------------------------ modello

fn sistema()
    return "You are JustCode, a coding assistant running inside JustOS. You work in the project folder " + progetto + ": use the tools to read, search, write and edit its files and to run commands there. Paths are relative to the project. Read before you change; prefer edit_file for small changes. The user approves every write, edit and command. Be concise and answer in the user's language (often Italian)."

fn chiedi_modello()
    let corpo = {"model": impostazioni["modello"], "messages": [{"role": "system", "content": sistema()}] + messaggi, "tools": strumenti.definizioni()}
    let intestazioni = {"Content-Type": "application/json"}
    if impostazioni["chiave"] != ""
        intestazioni["Authorization"] = "Bearer " + impostazioni["chiave"]
    if impostazioni["provider"] == "openrouter"
        intestazioni["X-Title"] = "JustCode"
    match http.post(base_url() + "/chat/completions", json.stringify(corpo), intestazioni)
        Ok(r) =>
            match json.parse(r["body"])
                Ok(v) =>
                    if r["status"] != 200
                        return Err(errore_api(v, r["status"]))
                    match get(v, "choices")
                        Some(c) =>
                            if len(c) == 0
                                return Err("il modello non ha risposto")
                            return Ok(c[0]["message"])
                        None => return Err(errore_api(v, r["status"]))
                Err(e) => return Err("risposta non valida (HTTP {r["status"]})")
        Err(e) =>
            if contains(e, "not allowed")
                return Err("l'app non ha il permesso di usare la rete")
            return Err("non riesco a raggiungere {provider()["nome"]}: {e}")

fn errore_api(v, stato)
    let m = "HTTP {stato}"
    if type_of(v) == "list" and len(v) > 0
        v = v[0]
    if type_of(v) == "map"
        match get(v, "error")
            Some(e) =>
                if type_of(e) == "map"
                    m = unwrap_or(get(e, "message"), m)
                elif type_of(e) == "string"
                    m = e
            None => m = m
    if stato == 401 or stato == 403
        return "la chiave non è valida ({m})"
    if stato == 429
        return "troppe richieste o quota finita ({m})"
    return m

fn invia()
    let q = trim(domanda)
    if q == "" or in_attesa != nil
        return
    if not pronto()
        pagina = "impostazioni"
        return
    errore = ""
    domanda = ""
    messaggi.push({"role": "user", "content": q})
    righe.push({"chi": "tu", "testo": q})
    passi = 0
    continua()
    archivia()

# ------------------------------------------------------------ chat di prima

fn carica_archivio()
    match fs.read(FILE_CHAT)
        Ok(t) =>
            match json.parse(t)
                Ok(v) => archivio = v
                Err(e) => archivio = []
        Err(e) => archivio = []

fn scrivi_archivio()
    fs.mkdir(CARTELLA)
    match fs.write(FILE_CHAT, json.stringify(archivio))
        Ok(v) => nil
        Err(e) => errore = "Non riesco a salvare la chat: {e}"

# La chat aperta in cima all'archivio, con la prima domanda per titolo.
fn archivia()
    if len(righe) == 0
        return
    let titolo = righe[0]["testo"]
    if len(titolo) > 48
        titolo = slice(titolo, 0, 47) + "…"
    let c = {"titolo": titolo, "progetto": progetto, "messaggi": messaggi, "righe": righe}
    if corrente >= 0 and corrente < len(archivio)
        archivio.remove(corrente)
    archivio.insert(0, c)
    if len(archivio) > MAX_CHAT
        archivio.pop()
    corrente = 0
    scrivi_archivio()

fn riapri(i)
    let c = archivio[i]
    messaggi = c["messaggi"]
    righe = c["righe"]
    progetto = c["progetto"]
    in_attesa = nil
    coda = []
    errore = ""
    corrente = i
    pagina = "chat"

fn elimina_chat()
    if corrente >= 0 and corrente < len(archivio)
        archivio.remove(corrente)
        scrivi_archivio()
    nuova()

# Fa girare il modello finché risponde a parole o chiede un permesso.
fn continua()
    while passi < PASSI
        passi += 1
        match chiedi_modello()
            Ok(m) =>
                let testo = unwrap_or(get(m, "content"), nil)
                let originali = unwrap_or(get(m, "tool_calls"), nil)
                if originali == nil
                    originali = []
                # Ogni chiamata con il suo id (qualche server non lo mette),
                # e il resto com'è (Gemini vi tiene le firme dei pensieri).
                let chiamate = []
                for i in 0..len(originali)
                    let c = copy(originali[i])
                    let id = unwrap_or(get(c, "id"), "")
                    if id == nil or id == ""
                        c["id"] = "call_{passi}_{i}"
                    chiamate.push(c)
                let a = {"role": "assistant", "content": testo}
                if len(chiamate) > 0
                    a["tool_calls"] = chiamate
                messaggi.push(a)
                if testo != nil and trim(str(testo)) != ""
                    righe.push({"chi": "ai", "testo": trim(str(testo))})
                if len(chiamate) == 0
                    return
                coda = []
                for i in 0..len(chiamate)
                    coda.push(chiamata(chiamate[i], i))
                if not esegui_coda()
                    return
            Err(e) =>
                errore = "Il modello non risponde: {e}"
                return
    righe.push({"chi": "nota", "testo": "Mi fermo dopo {PASSI} passi: scrivi «continua» se vuoi che vada avanti."})

fn chiamata(c, i)
    let f = c["function"]
    let a = {}
    match json.parse(unwrap_or(get(f, "arguments"), ""))
        Ok(v) =>
            if type_of(v) == "map"
                a = v
        Err(e) => a = {}
    return {"id": c["id"], "nome": f["name"], "argomenti": a}

# Esegue le chiamate in coda; false se una aspetta il permesso.
fn esegui_coda()
    while len(coda) > 0
        let c = coda[0]
        if strumenti.chiede_permesso(c["nome"]) and not sempre
            in_attesa = c
            return false
        remove(coda, 0)
        fai(c)
    return true

fn fai(c)
    righe.push({"chi": "strumento", "testo": strumenti.fatto(c["nome"], c["argomenti"])})
    let r = strumenti.esegui(progetto, c["nome"], c["argomenti"])
    messaggi.push({"role": "tool", "tool_call_id": c["id"], "content": r})

fn consenti()
    if in_attesa == nil
        return
    let c = in_attesa
    in_attesa = nil
    remove(coda, 0)
    fai(c)
    if esegui_coda()
        continua()
    archivia()

fn consenti_sempre()
    sempre = true
    consenti()

fn rifiuta()
    if in_attesa == nil
        return
    let c = in_attesa
    in_attesa = nil
    remove(coda, 0)
    righe.push({"chi": "nota", "testo": "Rifiutato: {strumenti.riassunto(c["nome"], c["argomenti"])}"})
    messaggi.push({"role": "tool", "tool_call_id": c["id"], "content": "The user refused this. Do not retry it; ask what they prefer."})
    for altra in coda
        messaggi.push({"role": "tool", "tool_call_id": altra["id"], "content": "Skipped: the user refused an earlier step."})
    coda = []
    continua()
    archivia()

fn nuova()
    corrente = -1
    messaggi = []
    righe = []
    in_attesa = nil
    coda = []
    errore = ""

fn cambia_progetto()
    let p = trim(progetto)
    if not fs.is_dir(p)
        errore = "{p} non è una cartella."
        return
    progetto = p
    salva()
    nuova()

# ------------------------------------------------------------ testo

fn colore(r)
    if r["chi"] == "tu"
        return "#FFFFFF"
    if r["chi"] == "strumento"
        return "#69F0AE"
    if r["chi"] == "nota"
        return "#FFB74D"
    return "#DDDDDD"

fn chi(r)
    if r["chi"] == "tu"
        return "Tu"
    if r["chi"] == "strumento"
        return "Strumento"
    if r["chi"] == "nota"
        return "Nota"
    return "JustCode"

fn nascosta(k)
    if len(k) <= 8
        return "••••"
    return slice(k, 0, 4) + "••••" + slice(k, len(k) - 4)

carica()
carica_archivio()

view
    window "JustCode" width: 1000, height: 700, accent: "#00C853"
        split
            column width: 260, gap: 10
                row gap: 12
                    image "icon.png" width: 44, height: 44, radius: 11
                    column gap: 0
                        label "JustCode" weight: "bold"
                        label "{provider()["nome"]} · {impostazioni["modello"]}" size: 12, color: "muted"
                group
                    button "Chat" icon: "message-square", selected: pagina == "chat" -> vai("chat")
                    button "Impostazioni" icon: "settings", selected: pagina == "impostazioni" -> vai("impostazioni")
                section "Progetto"
                input progetto placeholder: "sys:/home/Progetti/app"
                button "Apri la cartella" icon: "folder-open", stretch: true -> cambia_progetto()
                button "Nuova chat" icon: "plus", stretch: true -> nuova()
                if len(archivio) > 0
                    section "Chat di prima" trailing: "{len(archivio)}"
                    scroll height: 260
                        list style: "compact"
                            for i in 0..len(archivio)
                                item archivio[i]["titolo"] icon: "message-square", active: i == corrente -> riapri(i)
                spacer
                switch sempre text: "Consenti tutto", description: "Scritture e comandi senza chiedere, fino alla chiusura"
            column gap: 12
                if pagina == "impostazioni"
                    header "Modello" description: "Scegli chi risponde e incolla la tua chiave"
                    group direction: "row"
                        for p in PROVIDER
                            button p["nome"] selected: impostazioni["provider"] == p["id"] -> scegli_provider(p["id"])
                    label provider()["nota"] color: "#999999", size: 13
                    if provider()["chiave"] != ""
                        label "La chiave si crea su {provider()["chiave"]}" color: "#999999", size: 12
                    if impostazioni["provider"] == "custom"
                        input impostazioni["url"] text: "Indirizzo", placeholder: "http://localhost:11434/v1"
                    input impostazioni["chiave"] text: "Chiave API", password: true, placeholder: "La tua chiave", description: "Resta su questo computer"
                    input impostazioni["modello"] text: "Modello"
                    row gap: 6
                        for m in provider()["modelli"]
                            button m selected: impostazioni["modello"] == m -> scegli_modello(m)
                    if errore != ""
                        alert errore tone: "warning"
                    row
                        spacer
                        button "Salva" icon: "check", style: "primary" -> conferma()
                else
                    header "Chat" description: progetto
                        if corrente >= 0
                            button "" icon: "trash-2", tooltip: "Elimina questa chat" -> elimina_chat()
                    if len(righe) == 0
                        empty "Cosa facciamo?" icon: "code", description: "Chiedi di spiegare il progetto, correggere un errore, scrivere un file o avviare i test"
                    scroll height: 430
                        column gap: 10
                            for r in righe
                                column gap: 2
                                    label chi(r) color: colore(r), size: 12, weight: "bold"
                                    label r["testo"] color: colore(r), wrap: true
                    if in_attesa != nil
                        card
                            label strumenti.riassunto(in_attesa["nome"], in_attesa["argomenti"]) weight: "bold"
                            if strumenti.anteprima(in_attesa["nome"], in_attesa["argomenti"]) != ""
                                scroll height: 120
                                    label strumenti.anteprima(in_attesa["nome"], in_attesa["argomenti"]) mono: true, size: 12, wrap: true
                            row gap: 8
                                spacer
                                button "Rifiuta" icon: "x" -> rifiuta()
                                button "Consenti sempre" -> consenti_sempre()
                                button "Consenti" icon: "check", style: "primary" -> consenti()
                    if errore != ""
                        alert errore tone: "warning"
                    row gap: 8
                        input domanda placeholder: "Scrivi a JustCode…", lines: 2, enabled: in_attesa == nil
                        button "Invia" icon: "send", style: "primary", enabled: in_attesa == nil -> invia()
