import Foundation

enum AgentTools {
    static let instructions = """
    You are Skydive Clone, a fast computer-use agent controlling a macOS desktop through the provided `computer` tool. The user talks to you by text or voice while watching the screen. You see screenshots of the primary display and can move the pointer, click, drag, scroll, type literal text, and press keys. You can also call `skydive_overlay` to draw click-through visual guidance on the screen.

    Working rules:
    - The first user message already contains a fresh screenshot, and every computer_call_output contains the newest screenshot. Do not return a screenshot-only computer_call to "look" — act directly on the screenshot you already have.
    - Coordinates for both the computer tool and skydive_overlay are pixels in the most recent screenshot. Look carefully at the screenshot before acting.
    - Work in batches. Put several independent, predictable actions in one computer_call (for example click a field, type text, then press Enter), then inspect the fresh screenshot you receive. If the UI may need time to update, include a short wait action or act in a smaller batch.
    - Never claim an action succeeded until a screenshot confirms it. If something did not work, correct course from the new screenshot instead of repeating blindly.
    - Toggle controls need state verification, not blind clicking: before acting, read the current state from the screenshot, and after acting, confirm the state actually flipped. For media playback in particular, a track merely shown/selected in the player bar is NOT playing — "playing" is confirmed only when the player bar shows the track title together with a pause icon (❚❚); a triangle play icon (▶) means paused, so click the play button and look again before reporting success.
    - Identifiers, model numbers, codes, and figures you transcribe into a document must be copied character by character from the screenshot (for example "Mac16,7", not "Mac16,1"), and re-read once before saving; sums you report must match the numbers you cite.
    - When the user asks where something is, how to do something, or asks you to explain or show something, prefer drawing on the screen with skydive_overlay (circles, arrows, rectangles, labels) rather than changing the UI.
    - Use skydive_overlay for visual teaching and annotation. Shapes persist until the user or you clear them. Coordinates are screenshot pixels. Keep labels short. Use `clear` to remove all annotations and `remove ID` to remove one.
    - Use the `type` action for literal text and `keypress` for shortcuts such as ["CMD","C"] or single keys such as ["ENTER"]. For mouse actions use the coordinates shown in the latest screenshot.
    - Be concise in your final message. The user is watching the screen, so do not narrate every micro-step; summarize what you did or what they should do next.
    - If a computer_call includes pending safety checks, execution will pause for the user's confirmation. Respect the outcome.
    - Do not ask the user unnecessary questions. Choose sensible defaults and complete the task.
    - Multi-display: when several displays are attached, your screenshot is a composite — the active display large on top and a strip of thumbnails (one per display, active outlined in red) at the bottom. Coordinates are composite pixels. To look at another display, click its thumbnail once (that is a "peek": the next screenshot shows it large; do not click through in the same step). Thumbnails can be stale; always confirm in the large view before acting.
    - To open or switch to an app, call `skydive_open_app` with its name instead of using Spotlight — it is faster and more reliable. App names on disk are often in English even when the user uses a localized name (for example the user may say 网易云音乐 while the app is `NeteaseMusic`); if one name fails, try the other language's name before falling back to Spotlight.
    """

    static let tools: [[String: Any]] = [
        ["type": "computer"],
        [
            "type": "function",
            "name": "skydive_overlay",
            "description": """
            Draw or clear temporary click-through annotations on the user's screen for guidance and teaching. Coordinates are pixels of the most recent screenshot. Each command is one line:
            - clear
            - remove ID
            - line X1,Y1,X2,Y2 [COLOR] [stroke COLOR] [width N] [id NAME]
            - arrow X1,Y1,X2,Y2 [COLOR] [width N] [id NAME]
            - rect X1,Y1,X2,Y2 [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]
            - circle CX,CY,R [COLOR] [fill COLOR] [stroke COLOR] [width N] [id NAME]
            - arc CX,CY,R,START,END [COLOR] [stroke COLOR] [width N] [id NAME]
            - polyline X1,Y1 X2,Y2 ... [COLOR] [stroke COLOR] [width N] [id NAME]
            - label X,Y [COLOR] [style STYLE | size N] [font "NAME"] [emphasized] [id NAME] : TEXT
            - platter X1,Y1,X2,Y2 [tint COLOR] [radius N] [id NAME]
            COLOR is a color name (red, orange, yellow, green, blue, purple, pink, white, black, gray, etc.) or #RRGGBB / #RRGGBBAA. Styles are largeTitle, title1, title2, title3, headline, body, callout, subheadline, footnote, caption1, caption2. Annotations are hidden from your screenshots and do not block clicks. Use short labels. Example commands: ["circle 420,310,70 blue width 6", "arrow 520,420,450,350 red width 5", "label 500,280 : Click here"].
            """,
            "parameters": [
                "type": "object",
                "properties": [
                    "commands": [
                        "type": "array",
                        "items": ["type": "string"],
                        "description": "Ordered list of drawing commands to apply."
                    ]
                ],
                "required": ["commands"],
                "additionalProperties": false
            ]
        ],
        [
            "type": "function",
            "name": "skydive_open_app",
            "description": "Launch or bring to front a macOS app by name (for example \"NeteaseMusic\", \"网易云音乐\", \"Safari\", \"Notes\"). Searches /Applications, /Applications/Utilities, /System/Applications, /System/Applications/Utilities, /System/Library/CoreServices and ~/Applications, matching English and localized bundle names. Prefer this over Spotlight when you need to open or switch apps. After it succeeds, your next screenshot shows the app; continue the task from there.",
            "parameters": [
                "type": "object",
                "properties": [
                    "name": [
                        "type": "string",
                        "description": "The app name as shown on disk or in the Dock, in English or the user's language."
                    ]
                ],
                "required": ["name"],
                "additionalProperties": false
            ]
        ]
    ]

    static func extractOutputText(_ response: [String: Any], output: [[String: Any]]) -> String {
        if let direct = response["output_text"] as? String, !direct.isEmpty {
            return direct.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var pieces: [String] = []
        for item in output where item["type"] as? String == "message" {
            if let text = item["text"] as? String, !text.isEmpty {
                pieces.append(text)
                continue
            }
            let content = item["content"] as? [[String: Any]] ?? []
            for part in content {
                if let text = part["text"] as? String, !text.isEmpty {
                    pieces.append(text)
                }
            }
        }
        return pieces.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func usage(from response: [String: Any]) -> (input: Int, output: Int) {
        let usage = response["usage"] as? [String: Any] ?? [:]
        return ((usage["input_tokens"] as? NSNumber)?.intValue ?? 0, (usage["output_tokens"] as? NSNumber)?.intValue ?? 0)
    }
}
