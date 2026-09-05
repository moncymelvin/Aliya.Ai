You are the lead architect and senior macOS systems engineer for a new product.

We are building a native macOS application that acts as a local AI Computer Robot / Digital Employee.

IMPORTANT: This is not a normal chatbot application.

The primary goal is to create a local software layer that can understand, observe, and control a Mac computer efficiently WITHOUT relying on cloud AI for normal computer interaction.

The architecture must be designed so that an external LLM such as Claude is used primarily for high-level reasoning, planning, unknown situations, and problem solving.

Claude must NOT be responsible for continuously observing screenshots, moving the mouse, or deciding every individual click.

The local software is the robot's body.

The external LLM is only an optional brain/consultant.

====================================================
CORE PRODUCT VISION
====================================================

We want to build an AI employee that can eventually perform tasks across a Mac.

Examples:

- Open and control applications
- Work with browsers
- Work with VS Code
- Work with Terminal
- Work with Xcode
- Control iOS Simulator
- Control Android Emulator in the future
- Read and interact with native macOS applications
- Perform repetitive workflows
- Learn reusable workflows after successfully completing tasks
- Detect unexpected situations
- Ask an external AI for reasoning only when needed
- Eventually support continuous visual understanding for applications where structured UI information is unavailable

The system should feel like an intelligent employee sitting at the computer.

However, the implementation must be LOCAL-FIRST.

====================================================
CRITICAL ARCHITECTURAL PRINCIPLES
====================================================

1. DO NOT use screenshots as the primary perception mechanism.

The primary way the robot understands the computer should be structured data.

Preferred observation hierarchy:

1. Native application API
2. Application-specific adapter
3. CLI / process control
4. Browser DOM
5. macOS Accessibility APIs
6. Local OCR / text recognition
7. Local visual perception
8. Raw screen coordinates

Screenshots may be used internally as a LAST RESORT for unsupported or custom interfaces.

Do not continuously send screenshots to an LLM.

2. DO NOT use Claude MCP tools or Claude's built-in computer-use capability to control the Mac.

We are building our OWN local computer-control engine.

The external LLM should receive structured context and return high-level reasoning or recommendations.

For example:

LOCAL ROBOT sends:

Goal:
Run the application.

Current structured state:
Xcode build failed.

Error:
Signing certificate missing.

Attempts:
Build attempted once.

Available actions:
- Inspect signing settings
- Inspect available certificates
- Change development team
- Retry build

The LLM returns reasoning such as:

"Inspect available development teams and select the appropriate signing team before retrying."

The LOCAL ROBOT decides how to execute that.

3. The robot runtime must be independent from any specific AI provider.

The architecture should allow:

Claude
OpenAI
Gemini
Local LLM
Future AI models

to be swapped through a common reasoning interface.

Do not tightly couple the robot core to Anthropic or any external AI provider.

4. The robot must be event-driven where possible.

Do not constantly poll the entire screen or accessibility tree.

Use system events and state changes when available.

Examples:

- Active application changed
- Window opened
- Window closed
- Focus changed
- UI element value changed
- Dialog appeared
- Process completed
- File changed
- Build completed
- Application crashed

The goal is to maintain an efficient local representation of the current computer state.

5. The robot should prefer semantic actions over coordinate actions.

Bad:

click(x: 450, y: 320)

Better:

perform(
    target: "Continue button",
    action: "press"
)

Best:

performIntent(
    intent: "continue_onboarding"
)

The system itself should resolve the best execution mechanism.

6. The system should prefer deterministic tools before UI manipulation.

Example:

If the task is:

"Run the project"

Do not first visually search for a Run button.

Check whether:

- CLI can run the project
- App adapter can run the project
- Native API can perform the action

Only use UI interaction when necessary.

====================================================
PRODUCT ARCHITECTURE
====================================================

Design the application around the following architecture:

USER
  |
  v
TASK ORCHESTRATOR
  |
  +---------------------------+
  |                           |
  v                           v
KNOWN SKILL / LOCAL TASK      UNKNOWN / AMBIGUOUS
  |                           |
  v                           v
LOCAL EXECUTION            REASONING GATEWAY
  |                           |
  |                        CLAUDE / OTHER LLM
  |                           |
  +-------------+-------------+
                |
                v
        UNIVERSAL STATE GRAPH
                |
     +----------+-----------+
     |          |           |
     v          v           v
PERCEPTION   ADAPTERS    SYSTEM EVENTS
     |          |           |
     +----------+-----------+
                |
                v
          ACTION ENGINE
                |
                v
               macOS

====================================================
TECHNOLOGY REQUIREMENTS
====================================================

The first version targets macOS only.

Prefer native macOS technologies.

Recommended direction:

- Core robot runtime: Swift
- UI: SwiftUI
- Local database: SQLite or another lightweight local storage solution
- Accessibility: native macOS Accessibility APIs
- Screen/window information: native macOS APIs
- OCR/text recognition: Apple's Vision framework where appropriate
- System integration: native macOS frameworks
- Process execution: native Swift/process APIs
- IPC: choose an appropriate low-latency local architecture
- External LLM integration: separate provider abstraction layer

Avoid Electron for the core robot runtime.

The core should be native and efficient.

If a helper service or separate process is architecturally beneficial, propose it.

====================================================
THE UNIVERSAL COMPUTER STATE GRAPH
====================================================

This is one of the most important parts of the system.

We need to create our own normalized representation of the computer.

Do not expose raw macOS Accessibility objects directly throughout the application.

Create internal domain models.

For example:

ComputerState

ApplicationNode
- id
- name
- bundleIdentifier
- processId
- state

WindowNode
- id
- applicationId
- title
- frame
- focused
- visible

UIElementNode
- stableId where possible
- role
- subrole
- label
- value
- description
- frame
- enabled
- focused
- visible
- actions
- parent
- children
- metadata

The state graph should eventually support multiple perception sources.

Examples:

macOS Accessibility
Browser DOM
VS Code adapter
Terminal adapter
iOS Simulator adapter
OCR
Local vision

All of these should normalize into a common representation where possible.

The state system must track:

- Current state
- State changes
- Confidence
- Source of information
- Timestamp
- Relationships between objects

Avoid rebuilding the entire state unnecessarily.

Use incremental updates when possible.

====================================================
PERCEPTION ENGINE
====================================================

Build perception as modular providers.

Suggested abstraction:

PerceptionProvider

Capabilities:

observe()
subscribe()
getChanges()
getCapabilities()

Implement initial providers:

1. macOS Accessibility Provider

Responsible for:

- Applications
- Windows
- UI hierarchy
- Focus
- Available actions
- Element values
- Element frames

2. Window/System Provider

Responsible for:

- Active application
- Window changes
- Process information
- Application launch/termination

3. OCR Provider

Use only when structured UI information is insufficient.

Return structured output:

DetectedText
- text
- frame
- confidence

4. Local Visual Provider

Initially keep this minimal.

Support:

- visual change detection
- image region tracking
- simple object/template detection where useful

Do not initially build a large local vision AI.

The architecture should allow adding one later.

====================================================
ACTION ENGINE
====================================================

Create a unified Action Engine.

The AI or task planner should not directly know implementation details.

It should express an intent.

Example:

RobotIntent:

- launch_application
- focus_application
- open_file
- run_project
- press
- set_text
- select
- scroll
- navigate
- wait_for
- verify

The Action Engine should resolve the best executor.

Execution priority:

1. Native API
2. Application adapter
3. CLI / process control
4. Browser DOM
5. Accessibility action
6. OCR-based targeting
7. Local visual targeting
8. Raw mouse/keyboard fallback

Example:

Intent:

"Press Continue"

The Action Engine should:

1. Search structured state
2. Find semantic match
3. Check accessibility action
4. Perform native press
5. Verify resulting state

Every action should return:

ActionResult

- success
- failure
- error
- resultingStateChanges
- executionMethod
- timestamp
- confidence

====================================================
ROBOT PRIMITIVES
====================================================

The first primitive API should remain small.

Start with something similar to:

observe()
find(query)
perform(action)
waitFor(condition)
launch(application)
focus(target)
getState()

Do not create hundreds of tiny public APIs initially.

Create a clean abstraction that can grow.

====================================================
SEMANTIC ELEMENT FINDER
====================================================

Implement a semantic element resolution system.

It should support:

Exact match:

find("Continue")

Fuzzy match:

find("continue button")

Contextual match:

find("primary action for onboarding")

The resolution order should initially be:

1. Exact label
2. Case-insensitive label
3. Fuzzy string match
4. Role + label
5. Context/parent hierarchy
6. Adapter-specific knowledge
7. OCR
8. Local visual fallback

Do not require an LLM for normal element matching.

====================================================
APPLICATION ADAPTER SYSTEM
====================================================

Create a plugin-like adapter architecture.

Suggested abstraction:

ApplicationAdapter

Capabilities:

canHandle(application)
observe()
execute(intent)
subscribe()
getCapabilities()

The first adapters should be:

1. Generic macOS Adapter

Fallback for any application using Accessibility APIs.

2. Terminal Adapter

Capabilities:

- Execute commands
- Capture stdout
- Capture stderr
- Get exit code
- Detect process completion

3. Browser Adapter

Architecture should support browser-specific implementations.

Capabilities:

- Read DOM
- Find elements
- Navigate
- Click
- Fill
- Extract structured data
- Observe page changes

Prefer a local browser extension + local bridge architecture if appropriate.

4. VS Code Adapter

Potentially use a VS Code extension and local communication bridge.

Capabilities should eventually include:

- Current workspace
- Open files
- Problems/errors
- Terminal state
- Running tasks
- File editing
- Extension communication

5. iOS Simulator Adapter

Capabilities should include:

- List simulators
- Launch simulator
- Boot/shutdown device
- Launch application
- Terminate application
- Query installed applications
- Interact with the simulated environment
- Gather available structured state when possible

Do not rely only on visually clicking the Simulator.

6. Xcode Adapter

Do not attempt to solve everything initially.

Start with useful capabilities such as:

- Identify open project
- Build/run status
- Errors
- Build completion
- Prefer command-line tools when more reliable

The adapter architecture should be extensible.

====================================================
TASK ORCHESTRATOR
====================================================

Create a local task orchestration engine.

Input:

User goal.

Example:

"Open VS Code, open my project, run it, and launch the iOS Simulator."

The orchestrator should determine:

1. Is there an existing skill?
2. Is this a known intent?
3. Can deterministic tools solve it?
4. Does it require exploration?
5. Is external reasoning required?

Flow:

TASK
  |
  v
SKILL MATCHER
  |
  +---- known skill ----> LOCAL EXECUTION
  |
  +---- unknown ---------> LOCAL EXPLORATION
                                |
                                v
                         CONFIDENT?
                          |      |
                         YES     NO
                          |      |
                          v      v
                       EXECUTE  REASONING GATEWAY

====================================================
SKILL / LEARNING SYSTEM
====================================================

Do not start with uncontrolled self-learning.

Instead, create a structured skill system.

A successful workflow can be stored as a reusable skill.

Example:

Skill:
test_onboarding

Trigger phrases:
- test onboarding
- run onboarding test

Preconditions:
- application available

Steps:
- launch app
- wait for initial screen
- press Get Started
- enter child information
- select date
- continue
- verify expected screen

Each step should use semantic intent, NOT raw coordinates whenever possible.

Skills should contain:

- ID
- Name
- Description
- Trigger patterns
- Preconditions
- Steps
- Verification conditions
- Success count
- Failure count
- Confidence
- Version
- Last updated

The system should not automatically overwrite successful skills blindly.

Failed or changed workflows should create a new candidate revision.

====================================================
REASONING GATEWAY
====================================================

Create an AI-provider-independent reasoning layer.

Define something conceptually like:

ReasoningProvider

reason(context) -> ReasoningResponse

Providers:

- Claude
- OpenAI
- Local model in the future

The robot core must not depend on any provider.

The reasoning context should be compact.

Send:

- Goal
- Current structured state
- Relevant history
- What was attempted
- Available possible actions
- Errors

Do NOT send:

- Continuous screenshots
- Entire computer history
- Entire UI tree if unnecessary

The provider response should be structured.

Example:

{
  "analysis": "...",
  "recommendedGoal": "...",
  "nextActions": [
    {
      "intent": "...",
      "target": "..."
    }
  ],
  "confidence": 0.0
}

The local robot must validate any recommended actions before executing them.

====================================================
SAFETY AND PERMISSIONS
====================================================

Design this from the beginning.

The application will eventually have powerful computer access.

Support:

- Accessibility permission
- Screen Recording permission only when necessary
- Automation permission when necessary
- File access controls
- Clear permission status
- Pause button
- Stop all actions button
- Emergency kill switch
- Action logging
- User approval policies

Do not silently perform destructive actions.

Actions should support risk categories:

LOW
MEDIUM
HIGH
CRITICAL

Examples:

LOW:
- Read UI
- Focus window
- Navigate

MEDIUM:
- Type text
- Modify file

HIGH:
- Delete files
- Send messages
- Submit forms

CRITICAL:
- Financial actions
- Credential changes
- Permanent deletion

The architecture should allow approval policies.

====================================================
OBSERVABILITY / DEBUGGING
====================================================

Build a good developer/debug mode.

I need to be able to inspect:

- Current computer state graph
- Active app
- Active window
- Detected UI elements
- State changes
- Selected adapter
- Action chosen
- Execution method
- Action result
- Why fallback occurred
- Task history

Create a debug interface later.

Initially, logs can be structured and accessible.

====================================================
MVP SCOPE
====================================================

DO NOT attempt to build the final AI employee immediately.

Build Version 0.1.

Version 0.1 success criteria:

The local macOS robot can:

1. Detect the active application.
2. Detect active windows.
3. Read the accessibility tree.
4. Normalize UI elements into our internal state graph.
5. Find an element by semantic query.
6. Perform accessibility actions.
7. Type text.
8. Press keyboard keys.
9. Launch and focus applications.
10. Wait for state conditions.
11. Execute terminal commands directly.
12. Return structured action results.

Initial proof:

Without Claude controlling the screen, the local robot should be able to execute a predefined task such as:

"Open VS Code and open a specified project."

Then:

"Run a specified project using the best available method."

The system should prefer direct/structured methods over visual clicking.

====================================================
DEVELOPMENT APPROACH
====================================================

You must NOT generate the entire project blindly.

Work in phases.

PHASE 1:
Analyze the existing repository and environment.

Before changing code:

1. Inspect the repository structure.
2. Identify existing technologies.
3. Explain your proposed architecture.
4. Identify required macOS permissions.
5. Propose the project/module structure.
6. Identify risks and unknowns.
7. Give me a Phase 1 implementation plan.

Do not start implementing until the architecture has been presented.

After approval or when instructed to proceed:

PHASE 2:
Implement the Robot Core foundation.

Start with:

- Native Swift project structure
- Core domain models
- Computer state
- Application/window discovery
- Accessibility permission management
- Accessibility tree reading
- Structured logging

PHASE 3:
Implement basic actions.

- Focus application
- Find element
- Press element
- Set text
- Keyboard input
- Wait for conditions

PHASE 4:
Implement the state update/event system.

PHASE 5:
Implement Terminal Adapter.

PHASE 6:
Implement Semantic Element Finder.

PHASE 7:
Implement skill/task architecture.

PHASE 8:
Add Browser Adapter.

PHASE 9:
Add VS Code Adapter.

PHASE 10:
Add iOS Simulator Adapter.

PHASE 11:
Add external reasoning gateway.

====================================================
CODING REQUIREMENTS
====================================================

1. Write production-quality code.

2. Prefer clean, modular architecture over shortcuts.

3. Do not create unnecessary abstractions.

4. Keep the first version simple.

5. Use protocols/interfaces where they provide real value.

6. Every major module should have a clear responsibility.

7. Do not tightly couple:
   - perception
   - world state
   - action execution
   - adapters
   - AI reasoning

8. Use async/await and modern Swift concurrency where appropriate.

9. Add structured logging.

10. Add tests for:
   - state normalization
   - semantic element matching
   - action resolution
   - skill execution logic

11. When using macOS APIs, verify actual API availability and avoid inventing APIs.

12. Before implementing a macOS-specific feature, inspect relevant current documentation or SDK APIs if needed.

13. Do not fake functionality with placeholders unless clearly marked.

14. If something cannot be implemented reliably, explain why before choosing a workaround.

15. Optimize for correctness and architecture first, then performance.

====================================================
IMPORTANT DECISION RULE
====================================================

Whenever you need to decide between:

A) Sending information to Claude

and

B) Solving it deterministically/local

Prefer B whenever possible.

The external AI should be an escalation mechanism, not the operating system.

====================================================
FIRST RESPONSE REQUIRED
====================================================

Do not start coding immediately.

First do the following:

1. Inspect the current project/repository.

2. Tell me whether the current project structure is suitable.

3. Propose the exact architecture and module structure.

4. Recommend whether this should be:
   - one native macOS app,
   - app + helper service,
   - or multiple local processes.

5. Explain the IPC architecture.

6. Define the core data models.

7. Define the first public/internal APIs.

8. List the macOS permissions required.

9. Create a detailed Phase 1 implementation checklist.

10. Identify anything in this specification that should be changed before coding.

After that, STOP and wait for my approval before making major architectural changes or implementing Phase 2.