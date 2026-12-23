# Agent Overview pilot protocol

**Planned study.** Can developers respond correctly in the intended pane
faster with the revised [Agent Overview](../USER_GUIDE.md) than with v3.0.0?

## Prepare both builds

- Invite 15–20 volunteers with consent. Use the same Mac, display, keyboard
  settings and initial focus for each person's two runs. Record macOS and
  both revisions. A is v3.0.0 (`aff9e84`). B is the candidate.
- Set up three simulated agents across eight local panes in two test windows.
  Create matched scripts X and Y with different labels and target positions.
  Keep event spacing, request lifetimes, distractors and action counts equal.
  Prepare an answer key with each trial's pane, request and expected response.
- Teach **⌥⌘A** and **⌥⇧⌘A** on both builds. Allow one untimed practice per
  build. Rotate volunteers evenly through AX→BY, BY→AX, AY→BX and BX→AY.
  Reset queues, input ownership and unread marks between trials.

## Run each script

| Trial | Correct response |
| --- | --- |
| A waiting prompt arrives beside a silent working agent. | Send the specified reply once in the waiting pane. Leave the quiet agent alone. |
| Two visible windows receive different approval requests. | Deny the named request on its original sheet. Leave the other request untouched. |
| An expired request remains in History when a new one arrives. | Deny only the live request. Never retry the expired one. |

Use the [local demo](../AGENT_DEMO.md) for harmless command requests. Have
the facilitator clear distractor requests after each timed trial.
After timing, ask what a reply, an interrupt and a repeated activity report
establish. Only the new report should refresh the activity age. Neither input
nor elapsed time proves progress or exit.

Repeat with keyboard navigation and with a VoiceOver user. Check that focus
starts in the table, arrows and Return reach the intended pane, and the user
can read report source, age, input hint and sheet time separately. Check that
ticks leave focus and speech undisturbed. Closing the selected pane must
clear selection without targeting another pane. Record issues separately
from timing. See [accessibility checks](../ACCESSIBILITY.md).

## Score and decide

Use one monotonic clock from host acceptance of the target event to the
correct pane accepting input or the host recording the intended decision.
Record anonymous trial IDs, order, elapsed time and outcomes only. Exclude
provider and command runtime. Measure receipt-to-paint latency separately.

Stop at the earlier of 60 seconds or host expiry. Record wrong-target
actions even if later corrected. Count misses, timeouts and expiries as
failures. Keep their elapsed times as censored observations, never successful
responses. Flag interruptions and report exclusions with reasons.

For each participant, compare median times on tasks completed correctly
in both builds. Report the median and interquartile range of
`100 × (A − B) / A`, matched counts, participants without pairs and all
failure rates by build and order. **30% faster** is a stretch target.
Pause expansion if time fails to improve or errors increase. Investigate
any wrong-pane input or duplicate dispatch before proceeding.
