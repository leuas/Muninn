import CryptoKit
import Foundation
import SQLite3

enum AnkiExportFormat: String, CaseIterable, Identifiable {
    case apkg = "Anki Deck Package (.apkg)"
    case tsv = "Anki Text Import (.tsv)"
    case csv = "CSV Spreadsheet (.csv)"

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .apkg: return "apkg"
        case .tsv: return "tsv"
        case .csv: return "csv"
        }
    }
}

enum AnkiExportError: LocalizedError {
    case emptySelection
    case sqliteFailed(String)
    case zipFailed(String)
    case ankiConnectError(String)

    var errorDescription: String? {
        switch self {
        case .emptySelection:
            return "No words selected for export."
        case .sqliteFailed(let msg):
            return "SQLite error while creating Anki package: \(msg)"
        case .zipFailed(let msg):
            return "Failed to package .apkg archive: \(msg)"
        case .ankiConnectError(let msg):
            return "AnkiConnect error: \(msg)"
        }
    }
}

final class AnkiExporter {
    static let shared = AnkiExporter()

    private init() {}

    // MARK: - 1. Anki Text Import (.tsv with Anki 2.1.54+ headers)

    func exportTSV(words: [SavedWord], deckName: String, to destinationURL: URL) throws {
        guard !words.isEmpty else { throw AnkiExportError.emptySelection }

        var lines: [String] = [
            "#separator:tab",
            "#html:true",
            "#deck:\(deckName)",
            "#notetype:Basic",
            "#tags column:3"
        ]

        for item in words {
            let frontHTML = buildFrontHTML(for: item)
            let backHTML = buildBackHTML(for: item)
            let tags = item.tags.joined(separator: " ")

            let row = [
                sanitizeTSVField(frontHTML),
                sanitizeTSVField(backHTML),
                sanitizeTSVField(tags)
            ].joined(separator: "\t")
            lines.append(row)
        }

        let content = lines.joined(separator: "\n")
        try content.write(to: destinationURL, atomically: true, encoding: .utf8)
    }

    // MARK: - 2. Full CSV Export (.csv)

    func exportCSV(words: [SavedWord], to destinationURL: URL) throws {
        guard !words.isEmpty else { throw AnkiExportError.emptySelection }

        var lines: [String] = [
            "Word,Lemma,Phonetic,PartOfSpeech,Definition,Translation,Context,Notes,SourceApp,Tags,CreatedAt"
        ]

        let iso = ISO8601DateFormatter()
        for item in words {
            let cols = [
                item.word,
                item.lemma,
                item.phonetic,
                item.partOfSpeech,
                item.definition,
                item.translation,
                item.contextSentence,
                item.notes,
                item.sourceApp,
                item.tags.joined(separator: " "),
                iso.string(from: item.createdAt)
            ].map(escapeCSV)
            lines.append(cols.joined(separator: ","))
        }

        try lines.joined(separator: "\n").write(to: destinationURL, atomically: true, encoding: .utf8)
    }

    // MARK: - 3. Native Anki Package (.apkg via built-in SQLite3 + /usr/bin/zip)

    func exportAPKG(
        words: [SavedWord],
        deckName: String,
        includeScreenshots: Bool,
        wordStore: WordStore = .shared,
        to destinationURL: URL
    ) throws {
        guard !words.isEmpty else { throw AnkiExportError.emptySelection }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MuninnAPKG_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dbURL = tempDir.appendingPathComponent("collection.anki2")
        let nowSec = Int64(Date().timeIntervalSince1970)
        let nowMs = nowSec * 1000
        let deckID: Int64 = 1700000001000 + abs(Int64(deckName.hashValue % 100000))
        let modelID: Int64 = 1700000002027

        // Prepare media files map
        var mediaMap: [String: String] = [:]
        var mediaIndex = 0
        var wordScreenshotTag: [UUID: String] = [:]

        if includeScreenshots {
            for item in words {
                if let shotURL = wordStore.screenshotURL(for: item),
                   let data = try? Data(contentsOf: shotURL) {
                    let mediaFilename = "lookupper_\(item.id.uuidString.prefix(8)).png"
                    let numberedURL = tempDir.appendingPathComponent("\(mediaIndex)")
                    try data.write(to: numberedURL)
                    mediaMap["\(mediaIndex)"] = mediaFilename
                    wordScreenshotTag[item.id] = "<img src=\"\(mediaFilename)\">"
                    mediaIndex += 1
                }
            }
        }

        // Write media JSON
        let mediaJSONData = try JSONSerialization.data(withJSONObject: mediaMap, options: [])
        try mediaJSONData.write(to: tempDir.appendingPathComponent("media"))

        // Build SQLite database
        var db: OpaquePointer?
        guard sqlite3_open(dbURL.path, &db) == SQLITE_OK, let db else {
            throw AnkiExportError.sqliteFailed("Could not open SQLite database")
        }
        defer { sqlite3_close(db) }

        let schemaSQL = """
        CREATE TABLE col (
            id integer primary key,
            crt integer not null,
            mod integer not null,
            scm integer not null,
            ver integer not null,
            dty integer not null,
            usn integer not null,
            ls integer not null,
            conf text not null,
            models text not null,
            decks text not null,
            dconf text not null,
            tags text not null
        );
        CREATE TABLE notes (
            id integer primary key,
            guid text not null,
            mid integer not null,
            mod integer not null,
            usn integer not null,
            tags text not null,
            flds text not null,
            sfld integer not null,
            csum integer not null,
            flags integer not null,
            data text not null
        );
        CREATE TABLE cards (
            id integer primary key,
            nid integer not null,
            did integer not null,
            ord integer not null,
            mod integer not null,
            usn integer not null,
            type integer not null,
            queue integer not null,
            due integer not null,
            ivl integer not null,
            factor integer not null,
            reps integer not null,
            lapses integer not null,
            left integer not null,
            odue integer not null,
            odid integer not null,
            flags integer not null,
            data text not null
        );
        CREATE TABLE revlog (
            id integer primary key,
            cid integer not null,
            usn integer not null,
            ease integer not null,
            ivl integer not null,
            lastIvl integer not null,
            factor integer not null,
            time integer not null,
            type integer not null
        );
        CREATE TABLE graves (
            usn integer not null,
            oid integer not null,
            type integer not null
        );
        CREATE INDEX ix_notes_usn on notes (usn);
        CREATE INDEX ix_cards_usn on cards (usn);
        CREATE INDEX ix_revlog_usn on revlog (usn);
        CREATE INDEX ix_cards_nid on cards (nid);
        CREATE INDEX ix_cards_sched on cards (did, queue, due);
        CREATE INDEX ix_revlog_cid on revlog (cid);
        CREATE INDEX ix_notes_csum on notes (csum);
        """

        try execSQL(db, schemaSQL)

        let confJSON = jsonString([
            "nextPos": 1,
            "estTimes": true,
            "activeDecks": [1],
            "sortType": "noteFld",
            "timeLim": 0,
            "sortBackwards": false,
            "addToCur": true,
            "curDeck": deckID,
            "newBury": true,
            "newSpread": 0,
            "dueCounts": true,
            "curModel": "\(modelID)",
            "collapseTime": 1200
        ])

        let fieldsSpec: [[String: Any]] = [
            "Word", "Lemma", "Phonetic", "PartOfSpeech",
            "Definition", "Translation", "Context", "Notes", "Screenshot", "SourceApp"
        ].enumerated().map { idx, name in
            [
                "name": name,
                "ord": idx,
                "sticky": false,
                "rtl": false,
                "font": "Arial",
                "size": 20,
                "media": []
            ]
        }

        let frontTemplate = """
        <div class="muninn-card">
          <div class="header">
            <span class="word">{{Word}}</span>
            {{#Phonetic}}<span class="phonetic">{{Phonetic}}</span>{{/Phonetic}}
          </div>
          {{#Context}}<div class="context">{{Context}}</div>{{/Context}}
          {{#Screenshot}}<div class="shot">{{Screenshot}}</div>{{/Screenshot}}
        </div>
        """

        let backTemplate = """
        <div class="muninn-card">
          <div class="back-header">
            <span class="word-sm">{{Word}}</span>
            {{#Phonetic}}<span class="phonetic-sm">{{Phonetic}}</span>{{/Phonetic}}
            {{#PartOfSpeech}}<span class="pos">{{PartOfSpeech}}</span>{{/PartOfSpeech}}
            {{#Lemma}}<span class="lemma">Base: {{Lemma}}</span>{{/Lemma}}
          </div>
          {{#Translation}}
          <div class="translation-box">
            <div class="section-label">In This Context</div>
            <div class="translation">{{Translation}}</div>
          </div>
          {{/Translation}}
          {{#Definition}}
          <div class="definition-box">
            <div class="section-label">Definition</div>
            <div class="definition">{{Definition}}</div>
          </div>
          {{/Definition}}
          {{#Notes}}
          <div class="notes-box">
            <div class="section-label">Notes</div>
            <div class="notes">{{Notes}}</div>
          </div>
          {{/Notes}}
          {{#SourceApp}}<div class="footer"><span class="source">{{SourceApp}}</span></div>{{/SourceApp}}
        </div>
        """

        let cardCSS = """
        .card {
          font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", sans-serif;
          font-size: 16px;
          text-align: left;
          color: #1c1917;
          background-color: #faf9f6;
          line-height: 1.55;
          padding: 20px 16px;
        }
        .nightMode .card, .night_mode .card {
          color: #f4f4f5;
          background-color: #18181b;
        }
        .muninn-card {
          max-width: 600px;
          margin: 0 auto;
        }
        .header {
          display: flex;
          flex-wrap: wrap;
          align-items: baseline;
          gap: 10px;
          margin-bottom: 14px;
        }
        .word {
          font-family: Georgia, "New York", "Times New Roman", serif;
          font-size: 30px;
          font-weight: 700;
          letter-spacing: -0.02em;
          color: #18181b;
        }
        .nightMode .word, .night_mode .word { color: #fafafa; }
        .phonetic {
          font-family: "SF Mono", Menlo, monospace;
          font-size: 13px;
          color: #71717a;
          background: #f0eee9;
          padding: 2px 8px;
          border-radius: 999px;
        }
        .nightMode .phonetic, .night_mode .phonetic {
          color: #a1a1aa;
          background: #27272a;
        }
        .context {
          font-size: 15.5px;
          line-height: 1.6;
          color: #27272a;
          padding: 12px 14px;
          background: #ffffff;
          border: 1px solid #e7e5e0;
          border-left: 3px solid #b48a3e;
          border-radius: 8px;
          margin: 12px 0 14px;
        }
        .nightMode .context, .night_mode .context {
          color: #e4e4e7;
          background: #222226;
          border-color: #323238;
          border-left-color: #d4a84f;
        }
        .hl {
          background: #fef08a;
          color: #1c1917;
          font-weight: 700;
          padding: 1px 5px;
          border-radius: 4px;
        }
        .nightMode .hl, .night_mode .hl {
          background: rgba(234, 179, 8, 0.30);
          color: #fef08a;
        }
        .shot {
          margin-top: 12px;
          text-align: center;
        }
        .shot img {
          max-width: 100%;
          max-height: 300px;
          object-fit: contain;
          border-radius: 10px;
          border: 1px solid #e5e3de;
          box-shadow: 0 2px 10px rgba(0, 0, 0, 0.06);
        }
        .nightMode .shot img, .night_mode .shot img {
          border-color: #323238;
          box-shadow: 0 2px 12px rgba(0, 0, 0, 0.35);
        }
        .back-header {
          display: flex;
          flex-wrap: wrap;
          align-items: center;
          gap: 8px;
          padding-bottom: 12px;
          margin-bottom: 14px;
          border-bottom: 1px solid #e7e5e0;
        }
        .nightMode .back-header, .night_mode .back-header {
          border-bottom-color: #2e2e34;
        }
        .word-sm {
          font-family: Georgia, "New York", serif;
          font-size: 20px;
          font-weight: 700;
        }
        .phonetic-sm {
          font-family: "SF Mono", Menlo, monospace;
          font-size: 12.5px;
          color: #71717a;
        }
        .pos {
          display: inline-block;
          font-size: 11.5px;
          font-weight: 600;
          text-transform: lowercase;
          color: #8a6421;
          background: #f6eedb;
          padding: 2px 8px;
          border-radius: 999px;
        }
        .nightMode .pos, .night_mode .pos {
          color: #e9c472;
          background: #332a18;
        }
        .lemma {
          font-size: 12.5px;
          color: #71717a;
        }
        .section-label {
          font-size: 11px;
          font-weight: 600;
          letter-spacing: 0.06em;
          text-transform: uppercase;
          color: #8c877d;
          margin-bottom: 4px;
        }
        .nightMode .section-label, .night_mode .section-label {
          color: #8e8e98;
        }
        .translation-box {
          background: #f5efe0;
          border: 1px solid #eadec2;
          border-radius: 10px;
          padding: 12px 14px;
          margin-bottom: 14px;
        }
        .nightMode .translation-box, .night_mode .translation-box {
          background: #25221b;
          border-color: #3d3524;
        }
        .translation {
          font-size: 20px;
          font-weight: 700;
          color: #1c1917;
          line-height: 1.35;
        }
        .nightMode .translation, .night_mode .translation {
          color: #fef3c7;
        }
        .definition-box {
          background: #ffffff;
          border: 1px solid #e7e5e0;
          border-radius: 10px;
          padding: 12px 14px;
          margin-bottom: 12px;
        }
        .nightMode .definition-box, .night_mode .definition-box {
          background: #222226;
          border-color: #323238;
        }
        .definition {
          font-size: 15px;
          white-space: pre-wrap;
          color: #3f3f46;
          line-height: 1.62;
        }
        .nightMode .definition, .night_mode .definition {
          color: #d4d4d8;
        }
        .notes-box {
          padding: 10px 14px;
          border-left: 2px solid #d4d4d8;
          margin-top: 10px;
        }
        .notes {
          font-size: 14px;
          color: #52525b;
          font-style: italic;
        }
        .nightMode .notes, .night_mode .notes {
          color: #a1a1aa;
        }
        .footer {
          margin-top: 14px;
          display: flex;
          justify-content: flex-end;
        }
        .source {
          font-size: 11.5px;
          color: #8c877d;
          background: #f0eee9;
          padding: 2px 8px;
          border-radius: 6px;
        }
        .nightMode .source, .night_mode .source {
          color: #a1a1aa;
          background: #27272a;
        }
        """

        let modelsJSON = jsonString([
            "\(modelID)": [
                "id": modelID,
                "name": "Muninn v2",
                "type": 0,
                "mod": nowSec,
                "usn": -1,
                "sortf": 0,
                "did": deckID,
                "tmpls": [
                    [
                        "name": "Recognition",
                        "ord": 0,
                        "qfmt": frontTemplate,
                        "afmt": backTemplate,
                        "bqfmt": "",
                        "bafmt": "",
                        "did": NSNull(),
                        "bfont": "",
                        "bsize": 0
                    ]
                ],
                "flds": fieldsSpec,
                "css": cardCSS,
                "latexPre": "\\documentclass[12pt]{article}\n\\special{papersize=3in,5in}\n\\usepackage[utf8]{inputenc}\n\\usepackage{amssymb,amsmath}\n\\pagestyle{empty}\n\\setlength{\\parindent}{0in}\n\\begin{document}\n",
                "latexPost": "\\end{document}",
                "latexsvg": false,
                "req": [[0, "all", [0]]]
            ]
        ])

        let decksJSON = jsonString([
            "1": [
                "id": 1,
                "mod": nowSec,
                "name": "Default",
                "usn": 0,
                "lrnToday": [0, 0],
                "revToday": [0, 0],
                "newToday": [0, 0],
                "timeToday": [0, 0],
                "collapsed": false,
                "browserCollapsed": false,
                "desc": "",
                "dyn": 0,
                "conf": 1,
                "extendNew": 0,
                "extendRev": 0
            ],
            "\(deckID)": [
                "id": deckID,
                "mod": nowSec,
                "name": deckName,
                "usn": -1,
                "lrnToday": [0, 0],
                "revToday": [0, 0],
                "newToday": [0, 0],
                "timeToday": [0, 0],
                "collapsed": false,
                "browserCollapsed": false,
                "desc": "Exported from Muninn",
                "dyn": 0,
                "conf": 1,
                "extendNew": 0,
                "extendRev": 0
            ]
        ])

        let dconfJSON = jsonString([
            "1": [
                "id": 1,
                "mod": 0,
                "name": "Default",
                "usn": 0,
                "maxTaken": 60,
                "autoplay": true,
                "timer": 0,
                "replayq": true,
                "new": [
                    "bury": false,
                    "delays": [1, 10],
                    "initialFactor": 2500,
                    "ints": [1, 4, 0],
                    "order": 1,
                    "perDay": 20
                ],
                "rev": [
                    "bury": false,
                    "ease4": 1.3,
                    "ivlFct": 1,
                    "maxIvl": 36500,
                    "perDay": 200,
                    "hardFactor": 1.2
                ],
                "lapse": [
                    "delays": [10],
                    "leechAction": 1,
                    "leechFails": 8,
                    "minInt": 1,
                    "mult": 0
                ]
            ]
        ])

        // Insert col row
        var colStmt: OpaquePointer?
        let colInsert = "INSERT INTO col VALUES (1, ?, ?, ?, 11, 0, 0, 0, ?, ?, ?, ?, '{}')"
        guard sqlite3_prepare_v2(db, colInsert, -1, &colStmt, nil) == SQLITE_OK else {
            throw AnkiExportError.sqliteFailed(lastSQLiteError(db))
        }
        defer { sqlite3_finalize(colStmt) }

        sqlite3_bind_int64(colStmt, 1, nowSec)
        sqlite3_bind_int64(colStmt, 2, nowMs)
        sqlite3_bind_int64(colStmt, 3, nowMs)
        bindText(colStmt, 4, confJSON)
        bindText(colStmt, 5, modelsJSON)
        bindText(colStmt, 6, decksJSON)
        bindText(colStmt, 7, dconfJSON)
        guard sqlite3_step(colStmt) == SQLITE_DONE else {
            throw AnkiExportError.sqliteFailed(lastSQLiteError(db))
        }

        // Insert notes and cards
        var noteStmt: OpaquePointer?
        var cardStmt: OpaquePointer?
        let noteInsert = "INSERT INTO notes VALUES (?, ?, ?, ?, -1, ?, ?, ?, ?, 0, '')"
        let cardInsert = "INSERT INTO cards VALUES (?, ?, ?, 0, ?, -1, 0, 0, ?, 0, 0, 0, 0, 0, 0, 0, 0, '')"
        guard sqlite3_prepare_v2(db, noteInsert, -1, &noteStmt, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, cardInsert, -1, &cardStmt, nil) == SQLITE_OK else {
            throw AnkiExportError.sqliteFailed(lastSQLiteError(db))
        }
        defer {
            sqlite3_finalize(noteStmt)
            sqlite3_finalize(cardStmt)
        }

        for (index, item) in words.enumerated() {
            let noteID = nowMs + Int64(index * 2 + 1)
            let cardID = nowMs + Int64(index * 2 + 2)
            let guid = String(item.id.uuidString.replacingOccurrences(of: "-", with: "").prefix(10))
            let tagsField = item.tags.isEmpty ? "" : " " + item.tags.joined(separator: " ") + " "

            let lemmaField = item.lemma.lowercased() == item.word.lowercased() ? "" : escapeHTML(item.lemma)
            let fields = [
                escapeHTML(item.word),
                lemmaField,
                escapeHTML(item.phonetic),
                escapeHTML(item.partOfSpeech),
                escapeHTML(item.definition).replacingOccurrences(of: "\n", with: "<br>"),
                escapeHTML(item.translation).replacingOccurrences(of: "\n", with: "<br>"),
                highlightWordInContext(item.contextSentence, word: item.word, lemma: item.lemma, inlineStyle: false),
                escapeHTML(item.notes).replacingOccurrences(of: "\n", with: "<br>"),
                wordScreenshotTag[item.id] ?? "",
                escapeHTML(item.sourceApp)
            ]
            let fldsJoined = fields.joined(separator: "\u{1F}")
            let checksum = fieldChecksum(item.word)

            sqlite3_reset(noteStmt)
            sqlite3_bind_int64(noteStmt, 1, noteID)
            bindText(noteStmt, 2, guid)
            sqlite3_bind_int64(noteStmt, 3, modelID)
            sqlite3_bind_int64(noteStmt, 4, nowSec)
            bindText(noteStmt, 5, tagsField)
            bindText(noteStmt, 6, fldsJoined)
            bindText(noteStmt, 7, item.word)
            sqlite3_bind_int64(noteStmt, 8, checksum)
            guard sqlite3_step(noteStmt) == SQLITE_DONE else {
                throw AnkiExportError.sqliteFailed(lastSQLiteError(db))
            }

            sqlite3_reset(cardStmt)
            sqlite3_bind_int64(cardStmt, 1, cardID)
            sqlite3_bind_int64(cardStmt, 2, noteID)
            sqlite3_bind_int64(cardStmt, 3, deckID)
            sqlite3_bind_int64(cardStmt, 4, nowSec)
            sqlite3_bind_int64(cardStmt, 5, Int64(index + 1))
            guard sqlite3_step(cardStmt) == SQLITE_DONE else {
                throw AnkiExportError.sqliteFailed(lastSQLiteError(db))
            }
        }

        // Remove existing destination file if present
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }

        // Package tempDir contents into .apkg zip archive using macOS built-in /usr/bin/zip
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = tempDir
        var args = ["-q", "-j", destinationURL.path, "collection.anki2", "media"]
        for key in mediaMap.keys.sorted() {
            args.append(key)
        }
        process.arguments = args

        let errPipe = Pipe()
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "zip exited with \(process.terminationStatus)"
            throw AnkiExportError.zipFailed(errText)
        }
    }

    // MARK: - 4. Optional Direct Sync via AnkiConnect

    func syncToAnkiConnect(words: [SavedWord], deckName: String, urlString: String) async throws -> Int {
        guard !words.isEmpty else { throw AnkiExportError.emptySelection }
        guard let url = URL(string: urlString) else {
            throw AnkiExportError.ankiConnectError("Invalid AnkiConnect URL")
        }

        // Ensure deck exists
        _ = try await callAnkiConnect(url: url, action: "createDeck", params: ["deck": deckName])

        var addedCount = 0
        for item in words {
            let note: [String: Any] = [
                "deckName": deckName,
                "modelName": "Basic",
                "fields": [
                    "Front": buildFrontHTML(for: item),
                    "Back": buildBackHTML(for: item)
                ],
                "options": [
                    "allowDuplicate": false
                ],
                "tags": item.tags
            ]
            do {
                _ = try await callAnkiConnect(url: url, action: "addNote", params: ["note": note])
                addedCount += 1
            } catch {
                // Skip duplicate note errors gracefully
                continue
            }
        }
        return addedCount
    }

    private func callAnkiConnect(url: URL, action: String, params: [String: Any]) async throws -> Any? {
        let payload: [String: Any] = [
            "action": action,
            "version": 6,
            "params": params
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        req.timeoutInterval = 5.0

        let (data, _) = try await URLSession.shared.data(for: req)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AnkiExportError.ankiConnectError("Unexpected response from AnkiConnect")
        }
        if let err = json["error"] as? String {
            throw AnkiExportError.ankiConnectError(err)
        }
        return json["result"]
    }

    // MARK: - Helpers

    private func buildFrontHTML(for item: SavedWord) -> String {
        var html = "<b>\(escapeHTML(item.word))</b>"
        if !item.phonetic.isEmpty {
            html += " <span style=\"color:#666;\">\(escapeHTML(item.phonetic))</span>"
        }
        if !item.contextSentence.isEmpty {
            let highlighted = highlightWordInContext(item.contextSentence, word: item.word, lemma: item.lemma, inlineStyle: true)
            html += "<br><br><i>\(highlighted)</i>"
        }
        return html
    }

    private func buildBackHTML(for item: SavedWord) -> String {
        var parts: [String] = []
        if !item.translation.isEmpty {
            parts.append("<div style=\"font-size:1.4em;font-weight:700;color:#155eef;margin-bottom:8px;\">\(escapeHTML(item.translation).replacingOccurrences(of: "\n", with: "<br>"))</div>")
        }
        if !item.partOfSpeech.isEmpty {
            parts.append("<i>[\(escapeHTML(item.partOfSpeech))]</i>")
        }
        if !item.lemma.isEmpty && item.lemma.lowercased() != item.word.lowercased() {
            parts.append("Base form: \(escapeHTML(item.lemma))")
        }
        if !item.definition.isEmpty {
            parts.append(escapeHTML(item.definition).replacingOccurrences(of: "\n", with: "<br>"))
        }
        if !item.notes.isEmpty {
            parts.append("Note: \(escapeHTML(item.notes))")
        }
        if !item.sourceApp.isEmpty {
            parts.append("<small style=\"color:#888;\">Source: \(escapeHTML(item.sourceApp))</small>")
        }
        return parts.joined(separator: "<br>")
    }

    private func sanitizeTSVField(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r\n", with: "<br>")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    private func escapeCSV(_ value: String) -> String {
        let escaped = value.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }

    private func highlightWordInContext(_ context: String, word: String, lemma: String, inlineStyle: Bool) -> String {
        let escaped = escapeHTML(context)
        let trimmedWord = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !escaped.isEmpty, !trimmedWord.isEmpty else { return escaped }

        // Build candidate patterns (handles hyphenated / de-hyphenated / lemma forms)
        var candidates: [String] = [trimmedWord]
        if trimmedWord.contains("-") {
            candidates.append(trimmedWord.replacingOccurrences(of: "-", with: ""))
        } else if trimmedWord.count >= 5 {
            // Also allow matching hyphenated line-wrap forms like "bar-coded" when word is "barcoded"
            candidates.append(trimmedWord)
        }
        if !lemma.isEmpty && lemma.lowercased() != trimmedWord.lowercased() {
            candidates.append(lemma)
        }

        let openTag = inlineStyle
            ? "<mark style=\"background:#fef08a;color:#1c1917;font-weight:700;padding:1px 4px;border-radius:4px;\">"
            : "<mark class=\"hl\">"
        let closeTag = "</mark>"

        for cand in candidates {
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: escapeHTML(cand)) + "\\b"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let nsRange = NSRange(escaped.startIndex..<escaped.endIndex, in: escaped)
                if regex.firstMatch(in: escaped, options: [], range: nsRange) != nil {
                    return regex.stringByReplacingMatches(
                        in: escaped,
                        options: [],
                        range: nsRange,
                        withTemplate: "\(openTag)$0\(closeTag)"
                    )
                }
            }
        }
        return escaped
    }

    private func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private func fieldChecksum(_ text: String) -> Int64 {
        let digest = Insecure.SHA1.hash(data: Data(text.utf8))
        let hexPrefix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
        return Int64(hexPrefix, radix: 16) ?? 0
    }

    private func jsonString(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private func execSQL(_ db: OpaquePointer, _ sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "Unknown SQLite error"
            sqlite3_free(errMsg)
            throw AnkiExportError.sqliteFailed(msg)
        }
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ text: String) {
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, index, (text as NSString).utf8String, -1, SQLITE_TRANSIENT)
    }

    private func lastSQLiteError(_ db: OpaquePointer) -> String {
        if let cStr = sqlite3_errmsg(db) {
            return String(cString: cStr)
        }
        return "Unknown SQLite error"
    }
}