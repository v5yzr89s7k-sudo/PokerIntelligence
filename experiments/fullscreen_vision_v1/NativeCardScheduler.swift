import Foundation
import CryptoKit
import CoreGraphics
import ImageIO
import Darwin

struct CardStop: Error, CustomStringConvertible {
    let description: String
    init(_ s: String) { description = s }
}

func requireCard(_ condition: Bool, _ reason: String) throws {
    if !condition { throw CardStop(reason) }
}

func sha(_ data: Data) -> String {
    SHA256.hash(data: data).map {
        String(format: "%02x", $0)
    }.joined()
}

func json(_ url: URL) throws -> [String: Any] {
    guard let value = try JSONSerialization.jsonObject(
        with: Data(contentsOf: url)
    ) as? [String: Any] else {
        throw CardStop("INVALID_JSON: " + url.lastPathComponent)
    }
    return value
}

func array(_ url: URL) throws -> [[String: Any]] {
    guard let value = try JSONSerialization.jsonObject(
        with: Data(contentsOf: url)
    ) as? [[String: Any]] else {
        throw CardStop("INVALID_JSON_ARRAY")
    }
    return value
}

func s(_ item: [String: Any], _ key: String) -> String {
    item[key] as? String ?? ""
}

func i(_ item: [String: Any], _ key: String) -> Int {
    item[key] as? Int ?? -1
}

struct CardTicket {
    let hand: String
    let frame: Int
    let kind: String
    let boardCount: Int
    let fingerprint: String

    var key: String {
        "\(hand)|\(kind)|\(boardCount)"
    }
}

func verifyFrame(
    _ session: URL,
    _ frames: [[String: Any]],
    hand: String,
    frame: Int,
    count: Int,
    hero: Bool
) -> CardTicket? {
    guard frame > 0 && frame <= frames.count else {
        return nil
    }

    let token = String(format: "%06d", frame)
    let path = "frames/\(token).jpg"
    let metadata = frames[frame - 1]

    guard i(metadata, "id") == frame,
          s(metadata, "file") == path,
          i(metadata, "width") == 3456,
          i(metadata, "height") == 2234,
          let image = try? Data(
              contentsOf: session.appendingPathComponent(path)
          ),
          let ocr = try? json(
              session.appendingPathComponent("local_ocr/\(token).json")
          ),
          let board = try? json(
              session.appendingPathComponent("local_board/\(token).json")
          ) else {
        return nil
    }

    let fingerprint = "sha256:" + sha(image)

    guard i(ocr, "frame") == frame,
          s(ocr, "sourceFingerprint") == fingerprint,
          i(board, "frame") == frame,
          s(board, "sourceFingerprint") == fingerprint,
          s(board, "hand") == hand,
          i(board, "visibleBoardCount") == count
    else {
        return nil
    }

    let capture = ocr["capture"] as? [String: Any] ?? [:]
    let lines = capture["lines"] as? [[String: Any]] ?? []

    guard lines.contains(where: {
        s($0, "text") == "Current:" + hand
    }) else {
        return nil
    }

    if hero {
        guard let cards = try? json(
            session.appendingPathComponent(
                "local_card_backs/\(token).json"
            )
        ),
        i(cards, "frame") == frame,
        s(cards, "hand") == hand,
        s(cards, "sourceFingerprint") == fingerprint
        else {
            return nil
        }

        let pairs = cards["faceUpPairs"] as? [[String: Any]] ?? []

        guard pairs.contains(where: { pair in
            let x = (pair["x"] as? NSNumber)?.doubleValue ?? -1
            let y = (pair["y"] as? NSNumber)?.doubleValue ?? -1
            return (0.49...0.56).contains(x) &&
                   (0.74...0.84).contains(y)
        }) else {
            return nil
        }
    }

    return CardTicket(
        hand: hand,
        frame: frame,
        kind: hero ? "hero" : "board",
        boardCount: count,
        fingerprint: fingerprint
    )
}

func cardPlan(
    session: URL,
    excluding: Set<String> = []
) throws -> [CardTicket] {
    let frames = try array(
        session.appendingPathComponent("frames.json")
    )

    let checkpoint = try json(
        session.appendingPathComponent("authoritative_checkpoint.json")
    )

    let cursor = i(checkpoint, "cursor")

    try requireCard(
        cursor >= 0 && cursor <= frames.count,
        "INVALID_AUTHORITATIVE_CURSOR"
    )

    guard let commits = checkpoint["commits"]
        as? [[String: Any]] else {
        throw CardStop("MISSING_COMMITTED_EVENTS")
    }

    let events = commits.flatMap {
        $0["accepted"] as? [[String: Any]] ?? []
    }

    var results = [CardTicket]()
    var seen = Set<String>()

    for event in events {
        guard s(event, "kind") == "street_visibility",
              i(event, "frame") <= cursor else {
            continue
        }

        let text = s(event, "text")
        let count: Int

        if text.hasPrefix("FLOP visible") {
            count = 3
        } else if text.hasPrefix("TURN visible") {
            count = 4
        } else if text.hasPrefix("RIVER visible") {
            count = 5
        } else {
            continue
        }

        let hand = s(event, "hand")
        let frame = i(event, "frame")
        let key = "\(hand)|board|\(count)"

        if excluding.contains(key) || seen.contains(key) {
            continue
        }

        if let ticket = verifyFrame(
            session, frames,
            hand: hand,
            frame: frame,
            count: count,
            hero: false
        ) {
            results.append(ticket)
            seen.insert(key)
        }
    }

    if cursor >= 2 {
        for frame in 2...cursor {
            let token = String(format: "%06d", frame)

            guard let board = try? json(
                session.appendingPathComponent(
                    "local_board/\(token).json"
                )
            ),
            i(board, "visibleBoardCount") == 0
            else {
                continue
            }

            let hand = s(board, "hand")
            let key = "\(hand)|hero|0"

            guard hand.range(
                of: "^[0-9]{8,12}$",
                options: .regularExpression
            ) != nil,
            !seen.contains(key),
            !excluding.contains(key)
            else {
                continue
            }

            if let ticket = verifyFrame(
                session, frames,
                hand: hand,
                frame: frame,
                count: 0,
                hero: true
            ),
            verifyFrame(
                session, frames,
                hand: hand,
                frame: frame - 1,
                count: 0,
                hero: true
            ) != nil {
                results.append(ticket)
                seen.insert(key)
            }
        }
    }

    return results.sorted {
        $0.frame < $1.frame
    }
}

func prompt(_ source: String, mode: String) throws -> String {
    let marker = "PROMPT_\(mode) = \"\"\""
    let components = source.components(separatedBy: marker)

    try requireCard(
        components.count == 2,
        "ESTABLISHED_CARD_PROMPT_CHANGED"
    )

    guard let end = components[1].range(of: "\"\"\"") else {
        throw CardStop("UNCLOSED_CARD_PROMPT")
    }

    let text = String(components[1][..<end.lowerBound])

    try requireCard(
        text.contains("Return RAW JSON ONLY") &&
        text.contains("Do not guess"),
        "ESTABLISHED_CARD_PROMPT_SAFETY_CHANGED"
    )

    return text
}

struct CardReader {
    let path: String
    let hash: String
    let prompt: String
}

func reader(_ root: URL, kind: String) throws -> CardReader {
    let path = kind == "hero"
        ? "src/api/hero_cards_reader_core.py"
        : "src/api/board_reader_core.py"

    let expected = kind == "hero"
        ? "d939f0eab853fd525f874689386c0e0d2c2c3a4cb892513639c6384395e9abbd"
        : "4d0e11ad83e376cb57fa26ffa37929e94de2a4fe0df3d6184d8f9075f6b32bcf"

    let data = try Data(
        contentsOf: root.appendingPathComponent(path)
    )

    try requireCard(
        sha(data) == expected,
        "ESTABLISHED_CARD_READER_HASH_CHANGED"
    )

    return CardReader(
        path: path,
        hash: expected,
        prompt: try prompt(
            String(decoding: data, as: UTF8.self),
            mode: kind == "hero" ? "CROP" : "BOTH"
        )
    )
}

func crop(_ source: Data, kind: String) throws -> Data {
    guard let imageSource = CGImageSourceCreateWithData(
        source as CFData, nil
    ),
    let image = CGImageSourceCreateImageAtIndex(
        imageSource, 0, nil
    ) else {
        throw CardStop("ORIGINAL_JPEG_UNREADABLE")
    }

    try requireCard(
        image.width == 3456 && image.height == 2234,
        "FULL_SCREEN_LAYOUT_CHANGED"
    )

    let rect = kind == "hero"
        ? CGRect(x: 1480, y: 1490, width: 590, height: 450)
        : CGRect(x: 1030, y: 875, width: 1440, height: 555)

    guard let piece = image.cropping(to: rect) else {
        throw CardStop("INVALID_CARD_CROP")
    }

    let buffer = NSMutableData()

    guard let destination = CGImageDestinationCreateWithData(
        buffer as CFMutableData,
        "public.jpeg" as CFString,
        1, nil
    ) else {
        throw CardStop("JPEG_ENCODER_UNAVAILABLE")
    }

    CGImageDestinationAddImage(
        destination, piece, nil
    )

    try requireCard(
        CGImageDestinationFinalize(destination),
        "CARD_CROP_WRITE_FAILED"
    )

    return buffer as Data
}

func apiKey() throws -> String {
    if let key = ProcessInfo.processInfo.environment["OPENAI_API_KEY"],
       !key.isEmpty {
        return key
    }

    let process = Process()
    let pipe = Pipe()

    process.executableURL = URL(
        fileURLWithPath: "/usr/bin/security"
    )

    process.arguments = [
        "find-generic-password",
        "-a", NSUserName(),
        "-s", "PokerIntelligence-OpenAI",
        "-w"
    ]

    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice

    try process.run()

    let bytes = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()

    let value = String(
        decoding: bytes, as: UTF8.self
    ).trimmingCharacters(in: .whitespacesAndNewlines)

    try requireCard(
        process.terminationStatus == 0 && !value.isEmpty,
        "EXISTING_API_KEY_NOT_AVAILABLE"
    )

    return value
}

func responseCards(
    _ data: Data,
    kind: String,
    boardCount: Int
) throws -> (cards: [String], confidence: Double) {
    let root = try JSONSerialization.jsonObject(
        with: data
    ) as? [String: Any] ?? [:]

    try requireCard(
        s(root, "status") == "completed",
        "API_RESPONSE_INCOMPLETE"
    )

    let output = root["output"] as? [[String: Any]] ?? []

    let texts = output.flatMap { row -> [String] in
        let content = row["content"] as? [[String: Any]] ?? []
        return content.compactMap {
            s($0, "type") == "output_text"
                ? $0["text"] as? String
                : nil
        }
    }

    try requireCard(
        texts.count == 1,
        "API_RESPONSE_AMBIGUOUS"
    )

    guard let first = texts[0].firstIndex(of: "{"),
          let last = texts[0].lastIndex(of: "}"),
          first <= last,
          let object = try JSONSerialization.jsonObject(
              with: Data(texts[0][first...last].utf8)
          ) as? [String: Any]
    else {
        throw CardStop("API_CARDS_NOT_JSON")
    }

    let field = kind == "hero" ? "hero_cards" : "board"
    let expected = kind == "hero" ? 2 : boardCount

    guard let raw = object[field] as? [String],
          raw.count == expected else {
        throw CardStop("CARD_COUNT_MISMATCH")
    }

    let ranks = Set("23456789TJQKA".map(String.init))
    let suits = Set("cdhs".map(String.init))

    var normalized = [String]()

    for card in raw {
        let chars = Array(card)

        guard chars.count == 2 else {
            throw CardStop("INVALID_CARD_NOTATION")
        }

        let rank = String(chars[0]).uppercased()
        let suit = String(chars[1]).lowercased()

        guard ranks.contains(rank), suits.contains(suit) else {
            throw CardStop("INVALID_CARD_RANK_OR_SUIT")
        }

        normalized.append(rank + suit)
    }

    try requireCard(
        Set(normalized).count == normalized.count,
        "DUPLICATE_CARDS"
    )

    let confidence = (
        object["confidence"] as? NSNumber
    )?.doubleValue ?? -1

    try requireCard(
        confidence >= 0.8 && confidence <= 1,
        "LOW_CARD_CONFIDENCE"
    )

    return (normalized, confidence)
}

func writeJSON(_ object: [String: Any], to url: URL) throws {
    let data = try JSONSerialization.data(
        withJSONObject: object,
        options: [.prettyPrinted, .sortedKeys]
    )

    try data.write(to: url, options: .atomic)
}

func runLive(
    session: URL,
    root: URL,
    hostPID: Int32
) async throws {
    let heroReader = try reader(root, kind: "hero")
    let boardReader = try reader(root, kind: "board")
    let key = try apiKey()

    let ledger = session.appendingPathComponent(
        "card_api_result_receipts.json"
    )

    let attemptsFile = session.appendingPathComponent(
        "card_api_attempts.json"
    )

    let existing = try json(ledger)

    try requireCard(
        s(existing, "schema") ==
            "PI_EXISTING_CARD_API_TRANSPORT_V1" &&
        (existing["requests"] as? [[String: Any]] ?? []).isEmpty,
        "CARD_LEDGER_NOT_EMPTY_AT_START"
    )

    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 45
    config.timeoutIntervalForResource = 60

    let client = URLSession(configuration: config)
    defer { client.invalidateAndCancel() }

    var attempted = Set<String>()
    var receipts = [[String: Any]]()
    var attempts = [[String: Any]]()
    var quarantined = Set<String>()
    var stoppedAt: Double?

    print("CARD_SCHEDULER_PID=\(getpid()) HOST_PID=\(hostPID)")
    print("CARD_API_BUDGET=12")

    while true {
        if kill(hostPID, 0) != 0 && stoppedAt == nil {
            stoppedAt = Date().timeIntervalSince1970
        }

        if let stopped = stoppedAt,
           Date().timeIntervalSince1970 - stopped > 8 {
            break
        }

        if attempted.count >= 12 {
            print("CARD_API_BUDGET_EXHAUSTED")
            break
        }

        guard let tickets = try? cardPlan(
            session: session,
            excluding: attempted
        ) else {
            try await Task.sleep(nanoseconds: 750_000_000)
            continue
        }

        guard let ticket = tickets.first(where: {
            !attempted.contains($0.key) &&
            !quarantined.contains($0.hand)
        }) else {
            try await Task.sleep(nanoseconds: 750_000_000)
            continue
        }

        attempted.insert(ticket.key)

        let selected = ticket.kind == "hero"
            ? heroReader : boardReader

        let filename = String(
            format: "frames/%06d.jpg", ticket.frame
        )

        let original = try Data(
            contentsOf: session.appendingPathComponent(filename)
        )

        let cropped = try crop(
            original, kind: ticket.kind
        )

        let responseName = String(
            format: "raw/%@_%06d.json",
            ticket.kind, ticket.frame
        )

        var status = "UNRESOLVED"

        do {
            var content: [[String: Any]] = [
                [
                    "type": "input_text",
                    "text": selected.prompt
                ]
            ]

            if ticket.kind == "board" {
                content.append([
                    "type": "input_image",
                    "image_url": "data:image/jpeg;base64," +
                        original.base64EncodedString()
                ])
            }

            content.append([
                "type": "input_image",
                "image_url": "data:image/jpeg;base64," +
                    cropped.base64EncodedString()
            ])

            let body: [String: Any] = [
                "model": "gpt-4.1-mini",
                "store": false,
                "input": [
                    [
                        "role": "user",
                        "content": content
                    ]
                ]
            ]

            var request = URLRequest(
                url: URL(
                    string: "https://api.openai.com/v1/responses"
                )!
            )

            request.httpMethod = "POST"
            request.setValue(
                "Bearer " + key,
                forHTTPHeaderField: "Authorization"
            )
            request.setValue(
                "application/json",
                forHTTPHeaderField: "Content-Type"
            )
            request.httpBody = try JSONSerialization.data(
                withJSONObject: body
            )

            let (response, header) = try await client.data(
                for: request
            )

            let code = (
                header as? HTTPURLResponse
            )?.statusCode ?? 0

            try requireCard(
                (200..<300).contains(code),
                "CARD_API_HTTP_\(code)"
            )

            let parsed = try responseCards(
                response,
                kind: ticket.kind,
                boardCount: ticket.boardCount
            )

            let compatible = receipts
                .filter { s($0, "hand") == ticket.hand }
                .allSatisfy { previous in
                    let existingCards =
                        previous["cards"] as? [String] ?? []

                    if s(previous, "kind") == ticket.kind {
                        if ticket.kind == "hero" {
                            return parsed.cards == existingCards
                        }

                        let length = min(
                            parsed.cards.count,
                            existingCards.count
                        )

                        return Array(parsed.cards.prefix(length)) ==
                            Array(existingCards.prefix(length))
                    }

                    return Set(parsed.cards).isDisjoint(
                        with: Set(existingCards)
                    )
                }

            if compatible {
                let rawPath = session.appendingPathComponent(
                    responseName
                )

                try response.write(
                    to: rawPath,
                    options: .atomic
                )

                receipts.append([
                    "schema": "PI_CARD_API_RECEIPT_V1",
                    "hand": ticket.hand,
                    "frame": ticket.frame,
                    "kind": ticket.kind,
                    "physical_board_count": ticket.boardCount,
                    "original_image_fingerprint":
                        ticket.fingerprint,
                    "crop_sha256": "sha256:" + sha(cropped),
                    "source_reader": selected.path,
                    "reader_sha256": "sha256:" + selected.hash,
                    "prompt_sha256": "sha256:" +
                        sha(Data(selected.prompt.utf8)),
                    "image_mode":
                        ticket.kind == "hero" ? "crop" : "both",
                    "model": "gpt-4.1-mini",
                    "status": "API_REPORTED_CARDS_UNPUBLISHED",
                    "cards": parsed.cards,
                    "raw_response_path": responseName,
                    "raw_response_sha256": "sha256:" +
                        sha(response),
                    "api_confidence": parsed.confidence,
                    "http_status": code
                ])

                status = "VALID_CARDS_" +
                    parsed.cards.joined(separator: "_")
            } else {
                receipts.removeAll {
                    s($0, "hand") == ticket.hand
                }

                quarantined.insert(ticket.hand)
                status = "CROSS_FRAME_CONFLICT_QUARANTINED"
            }

            try writeJSON([
                "schema": "PI_EXISTING_CARD_API_TRANSPORT_V1",
                "source_recording": session.lastPathComponent,
                "requests": receipts
            ], to: ledger)
        } catch {
            status = "CARD_RESULT_WITHHELD"
        }

        attempts.append([
            "hand": ticket.hand,
            "frame": ticket.frame,
            "kind": ticket.kind,
            "request_key": ticket.key,
            "status": status
        ])

        try writeJSON([
            "attempts": attempts
        ], to: attemptsFile)

        print(
            "CARD_API hand=\(ticket.hand) " +
            "frame=\(ticket.frame) kind=\(ticket.kind) " +
            "status=\(status)"
        )
    }

    print(
        "CARD_SCHEDULER_STOP attempted=\(attempted.count) " +
        "valid_receipts=\(receipts.count)"
    )
}

@main
struct NativeCardScheduler {
    static func main() async {
        do {
            let args = CommandLine.arguments

            if args.count == 4 && args[1] == "--plan" {
                let session = URL(
                    fileURLWithPath: args[2],
                    isDirectory: true
                )

                let planned = try cardPlan(session: session)

                let output = URL(fileURLWithPath: args[3])

                try writeJSON([
                    "requests": planned.map {
                        [
                            "hand": $0.hand,
                            "frame": $0.frame,
                            "kind": $0.kind,
                            "board_count": $0.boardCount
                        ] as [String: Any]
                    }
                ], to: output)

                for ticket in planned {
                    print(
                        "PLAN hand=\(ticket.hand) " +
                        "frame=\(ticket.frame) " +
                        "kind=\(ticket.kind) " +
                        "board=\(ticket.boardCount)"
                    )
                }

                let target = planned.filter {
                    $0.hand == "2881358841" &&
                    $0.kind == "board"
                }

                try requireCard(
                    target.count == 3 &&
                    target.contains {
                        $0.frame == 374 && $0.boardCount == 3
                    } &&
                    target.contains {
                        $0.frame == 402 && $0.boardCount == 4
                    } &&
                    target.contains {
                        $0.frame == 406 && $0.boardCount == 5
                    },
                    "ORIGINAL_POSTFLOP_SCHEDULE_MISMATCH"
                )

                print(
                    "CARD_SCHEDULER_ORIGINAL_412_PLAN_PASS"
                )
                return
            }

            if args.count == 5 && args[1] == "--live" {
                try await runLive(
                    session: URL(
                        fileURLWithPath: args[2],
                        isDirectory: true
                    ),
                    root: URL(
                        fileURLWithPath: args[3],
                        isDirectory: true
                    ),
                    hostPID: Int32(args[4]) ?? 0
                )
                return
            }

            throw CardStop("INVALID_SCHEDULER_ARGUMENTS")
        } catch {
            print("STOP: \(error)")
            Darwin.exit(3)
        }
    }
}
