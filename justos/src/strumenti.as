# strumenti.as — quello che il modello può fare nel progetto: leggere,
# elencare e cercare i file da solo; scrivere, modificare e avviare comandi
# solo dopo il permesso (main.as lo chiede). Ogni percorso resta dentro la
# cartella del progetto.

import fs
import os
import path
import json

let SALTA = [".git", "node_modules", "target", "dist", "build", ".venv", "__pycache__", ".next", ".cache"]
let MAX_TESTO = 60000

# Le funzioni nel formato di OpenAI (lo capiscono anche Gemini, Groq,
# OpenRouter e i server locali).
fn definizioni()
    return [
        funzione("read_file", "Read a text file of the project. Returns its lines numbered.", {"path": stringa("Path relative to the project"), "offset": intero("First line, 1-based (optional)"), "limit": intero("Max lines (optional)")}, ["path"]),
        funzione("list_files", "List the files of a folder of the project, recursively (skips .git, node_modules, target, dist).", {"path": stringa("Folder relative to the project, default \".\"")}, []),
        funzione("search", "Find a text (not a regex, case-insensitive) in the files of the project. Returns path:line: text.", {"text": stringa("Text to find"), "path": stringa("Folder, default \".\"")}, ["text"]),
        funzione("write_file", "Create or overwrite a file of the project with the given content. Asks the user first.", {"path": stringa("Path relative to the project"), "content": stringa("The whole new content")}, ["path", "content"]),
        funzione("edit_file", "Replace an exact text, which must appear once, in a file of the project. Asks the user first.", {"path": stringa("Path relative to the project"), "old_string": stringa("Exact text to replace, unique in the file"), "new_string": stringa("The new text")}, ["path", "old_string", "new_string"]),
        funzione("run_command", "Run a command in the project folder (a POSIX shell when the system has one). Asks the user first. Returns the exit code and the output.", {"command": stringa("The command line")}, ["command"])
    ]

fn funzione(nome, descrizione, proprieta, richiesti)
    return {"type": "function", "function": {"name": nome, "description": descrizione, "parameters": {"type": "object", "properties": proprieta, "required": richiesti}}}

fn stringa(d)
    return {"type": "string", "description": d}

fn intero(d)
    return {"type": "integer", "description": d}

# Gli strumenti che cambiano qualcosa, che aspettano il permesso.
fn chiede_permesso(nome)
    return nome == "write_file" or nome == "edit_file" or nome == "run_command"

# Il percorso vero di `rel` nel progetto, o nil se ne uscirebbe.
fn dentro(progetto, rel)
    let r = trim(replace(rel, "\\", "/"))
    if r == "" or r == "."
        return progetto
    if starts_with(r, "/") or contains(r, ":")
        return nil
    for p in split(r, "/")
        if p == ".."
            return nil
    while starts_with(r, "./")
        r = slice(r, 2)
    return path.join(progetto, r)

fn argomento(a, k, base)
    return unwrap_or(get(a, k), base)

# Esegue uno strumento; il risultato è sempre testo per il modello.
fn esegui(progetto, nome, a)
    if nome == "read_file"
        return leggi(progetto, argomento(a, "path", ""), argomento(a, "offset", 1), argomento(a, "limit", 0))
    if nome == "list_files"
        return elenca(progetto, argomento(a, "path", "."))
    if nome == "search"
        return cerca(progetto, argomento(a, "text", ""), argomento(a, "path", "."))
    if nome == "write_file"
        return scrivi(progetto, argomento(a, "path", ""), argomento(a, "content", ""))
    if nome == "edit_file"
        return modifica(progetto, argomento(a, "path", ""), argomento(a, "old_string", ""), argomento(a, "new_string", ""))
    if nome == "run_command"
        return comando(progetto, argomento(a, "command", ""))
    return "Error: unknown tool {nome}"

fn leggi(progetto, rel, da, quante)
    let p = dentro(progetto, rel)
    if p == nil
        return "Error: {rel} is outside the project"
    match fs.read(p)
        Ok(testo) =>
            let righe = lines(testo)
            let inizio = max(1, int(da))
            let fine = len(righe)
            if quante != nil and int(quante) > 0
                fine = min(fine, inizio - 1 + int(quante))
            let fuori = ""
            for i in (inizio - 1)..fine
                fuori += "{i + 1}\t{righe[i]}\n"
                if len(fuori) > MAX_TESTO
                    return fuori + "… (truncated at line {i + 1} of {len(righe)}; use offset to read more)"
            if fuori == ""
                return "(empty file or no lines in that range; the file has {len(righe)} lines)"
            return fuori
        Err(e) => return "Error: cannot read {rel}: {e}"

fn elenca(progetto, rel)
    let p = dentro(progetto, rel)
    if p == nil
        return "Error: {rel} is outside the project"
    let fuori = []
    raccogli(p, "", fuori, 0)
    if len(fuori) == 0
        return "(no files)"
    let testo = join(slice(fuori, 0, min(len(fuori), 500)), "\n")
    if len(fuori) > 500
        testo += "\n… and {len(fuori) - 500} more"
    return testo

fn raccogli(dir, prefisso, fuori, profondita)
    if profondita > 8 or len(fuori) > 2000
        return
    match fs.list(dir)
        Ok(nomi) =>
            for n in nomi
                if contains(SALTA, n)
                    continue
                let p = path.join(dir, n)
                if fs.is_dir(p)
                    raccogli(p, prefisso + n + "/", fuori, profondita + 1)
                else
                    fuori.push(prefisso + n)
        Err(e) => return

fn cerca(progetto, testo, rel)
    let p = dentro(progetto, rel)
    if p == nil
        return "Error: {rel} is outside the project"
    if testo == ""
        return "Error: empty text"
    let tutti = []
    raccogli(p, "", tutti, 0)
    let ago = lower(testo)
    let fuori = []
    for f in tutti
        match fs.read(path.join(p, f))
            Ok(t) =>
                let righe = lines(t)
                for i in 0..len(righe)
                    if contains(lower(righe[i]), ago)
                        fuori.push("{f}:{i + 1}: {slice(trim(righe[i]), 0, 200)}")
                        if len(fuori) >= 200
                            return join(fuori, "\n") + "\n… (first 200 matches)"
            Err(e) => continue
    if len(fuori) == 0
        return "No matches for \"{testo}\""
    return join(fuori, "\n")

fn scrivi(progetto, rel, contenuto)
    let p = dentro(progetto, rel)
    if p == nil
        return "Error: {rel} is outside the project"
    fs.mkdir(path.parent(p))
    match fs.write(p, contenuto)
        Ok(v) => return "Wrote {rel} ({len(lines(contenuto))} lines)"
        Err(e) => return "Error: cannot write {rel}: {e}"

fn conta(testo, ago)
    if ago == ""
        return 0
    return len(split(testo, ago)) - 1

fn modifica(progetto, rel, vecchio, nuovo)
    let p = dentro(progetto, rel)
    if p == nil
        return "Error: {rel} is outside the project"
    match fs.read(p)
        Ok(testo) =>
            let n = conta(testo, vecchio)
            if n == 0
                return "Error: old_string not found in {rel}"
            if n > 1
                return "Error: old_string appears {n} times in {rel}; add more context to make it unique"
            match fs.write(p, replace(testo, vecchio, nuovo))
                Ok(v) => return "Edited {rel}"
                Err(e) => return "Error: cannot write {rel}: {e}"
        Err(e) => return "Error: cannot read {rel}: {e}"

# I programmi Linux vedono i percorsi senza "sys:".
fn per_linux(p)
    if starts_with(p, "sys:")
        return slice(p, 4)
    return p

fn comando(progetto, riga)
    if trim(riga) == ""
        return "Error: empty command"
    let cd = "cd '" + replace(per_linux(progetto), "'", "'\\''") + "' && " + riga
    let esito = os.run("sh", ["-c", cd])
    if is_err(esito)
        # Senza una shell: il programma e i suoi argomenti, divisi dagli spazi.
        let parti = filter(split(riga, " "), |s| s != "")
        esito = os.run(parti[0], slice(parti, 1))
    match esito
        Ok(r) =>
            let out = r["stdout"] + r["stderr"]
            if len(out) > MAX_TESTO
                out = "… (output truncated)\n" + slice(out, len(out) - MAX_TESTO)
            return "exit code {r["code"]}\n{out}"
        Err(e) => return "Error: {e}"

# Una riga per l'utente: cosa fa il modello.
fn fatto(nome, a)
    let r = riassunto(nome, a)
    for v in [["Vuole scrivere", "Scrive"], ["Vuole modificare", "Modifica"], ["Vuole avviare", "Avvia"]]
        if starts_with(r, v[0])
            return v[1] + slice(r, len(v[0]))
    return r

# Una riga per l'utente: cosa vuole fare il modello.
fn riassunto(nome, a)
    if nome == "read_file"
        return "Legge {argomento(a, "path", "")}"
    if nome == "list_files"
        return "Elenca i file di {argomento(a, "path", ".")}"
    if nome == "search"
        return "Cerca «{argomento(a, "text", "")}»"
    if nome == "write_file"
        return "Vuole scrivere {argomento(a, "path", "")} ({len(lines(argomento(a, "content", "")))} righe)"
    if nome == "edit_file"
        return "Vuole modificare {argomento(a, "path", "")}"
    if nome == "run_command"
        return "Vuole avviare: {argomento(a, "command", "")}"
    return nome

# Il dettaglio da mostrare prima di dare il permesso.
fn anteprima(nome, a)
    if nome == "write_file"
        return slice(argomento(a, "content", ""), 0, 3000)
    if nome == "edit_file"
        return "– " + replace(argomento(a, "old_string", ""), "\n", "\n– ") + "\n+ " + replace(argomento(a, "new_string", ""), "\n", "\n+ ")
    return ""
