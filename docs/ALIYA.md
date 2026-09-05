# Aliya — the voice of the robot

Aliya (അലിയ) is the spoken persona on top of the AIRobot runtime: say his name, give her a
command, and he operates the Mac — narrating what he is doing and telling you how it went. Aliya is a man's name in Malayalam, and his voice is Rishi, the male Indian-English voice.
Everything he hears and says stays on this machine: recognition is Apple's on-device engine,
speech is the on-device synthesizer, and no audio leaves the Mac.

## Using her

1. Open **Aliya.AI** (in /Applications).
2. In the task panel, turn on **Listen for "Aliya"** (and leave **Speak** on).
   The first time, macOS asks for Microphone and Speech Recognition — grant both.
3. Say, in one breath or two:

   - *"Aliya, play Gangnam Style in YouTube."*
   - *"Aliya, open Postman and execute the top API."*
   - *"Aliya"* … (she answers "Yes?") … *"open the calculator."*

He acknowledges ("Okay — …"), narrates the steps of her media flows, and closes with the
outcome ("Done — it's playing." / "I couldn't finish — …").

## The rules he keeps

- **Nothing happens without his name.** The wake-word listener dispatches a command only when
  "Aliya" (or a recogniser's spelling of it — Alia, Aaliyah, Aleah…) was spoken, at a word
  boundary — "Australia" does not wake him. Text *before* his name is never the command.
- **She pauses her ears while she talks**, so he cannot transcribe his own voice back as a
  command.
- **Always-listening is opt-in and persistent.** The toggle is off until you turn it on; your
  choice is remembered.
- **He is a client, not an authority.** Every action goes through the same engine, safety
  floor and approval gates as everything else. A denied action comes back as him saying so.

## How "play X on YouTube" works

A deterministic local flow over the same public surface any client uses — no model involved:
open `youtube.com/results?search_query=X` in the browser, wait for the results, read the
accessibility tree, press the first link whose title matches the query, and verify. Each step is
spoken as it happens.

Anything that is not a recognised flow is handed to the robot as an ordinary goal
(skill → parse → explore), with the outcome summarised aloud.

## Language

Aliya speaks **English (India)** by default and can reply in **മലയാളം** — pick the language on his
home screen. Two honest platform limits, surfaced in the app when they apply: macOS currently has
no on-device Malayalam speech *recognition* (he keeps listening in Indian English, and still hears
his name spoken in Malayalam — അലിയ is in his wake vocabulary in both scripts), and Malayalam
*replies* need a Malayalam voice installed (System Settings ▸ Accessibility ▸ Spoken Content ▸
Manage Voices); until then replies fall back to Rishi. The "play … on YouTube" flow understands
both "play X on YouTube" and "യൂട്യൂബിൽ X പ്ലേ ചെയ്യൂ".

## Architecture

`RobotVoice` holds the pieces, each replaceable and none coupled to the others:

| Piece | Job |
|---|---|
| `SpeechRecognizer` | audio → text (Apple on-device; scripted fake for tests) |
| `SpeechSynthesizer` | text → audio (Apple on-device; scripted fake for tests) |
| `WakeWord` | find the name in a transcript, split name from command — pure logic, heavily tested |
| `WakeWordListener` | the always-on loop: silence-tolerant, pausable, restarts on hiccups |
| `AliyaAssistant` (app) | the persona: acknowledgment, narration, flows, outcome |

The app is branded **Aliya.AI**; its bundle identifier stays `com.airobot.app` and its signing
certificate is stable, which is why the Accessibility grant survives renames, rebuilds and
reinstalls.
