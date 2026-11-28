# Output review validation — TES-266

Human observation is pending. Record the Workbench build, operator role, observation date and repository before starting.

## Prepare the exercise

Use native Workbench on macOS with one real repository and three actual tasks. For each task, record its worktree and expected revision or build label in the observer's notes. Write down the expected destination and starting state before the participant opens the result.

| Task | What to prepare |
| --- | --- |
| Exploratory prototype | Two named alternatives and a recorded result. Write down the intended route or build for each alternative. |
| Small UI or copy change | An exact route and a visible way to distinguish the current result from a prior revision. Keep the prior revision available as the stale preview. |
| Interaction change | A stated starting state and a repeatable interaction. Include a linked PR with an actual failed check. |

Use three to five real sessions for the review exercise. For the Needs you timing check, use five sessions with one real permission request, one explicit question, one failed check, one recorded result awaiting review, and one working session. Place the stale preview in one of those sessions. Keep the expected answers in the observer's notes.

## Run the exercise

1. Start outside Needs you. Ask the participant to find the next blocker and start the clock with the cue. Stop when they identify the session and the reason it needs them. Record the title, reason and elapsed time.
2. Ask the participant to inspect each result. Time from the result cue until they identify the intended revision or build at the expected route and starting state. Record what they noticed about the stale preview and the failed check before revealing the expected answers.
3. Ask the participant to record a correction, accept a result they have verified as current and inspect Finish summary. Preserve the stale and failed evidence in the observation record. Record any repeated setup, clarification rounds and uncertainty about cleanup. Check that product acceptance leaves tool permission, publication and cleanup as separate decisions.
4. For the Needs you keyboard check, start in another destination with the sidebar hidden. With VoiceOver running, press Command-J and record the opened session and the title and reason spoken aloud. Bring the working session to a blocker while the existing entries are visible, then resolve the current requests, failed check and result review. Record changes in order and membership.

For preview results, reachability, source identity and the visible result each provide different evidence. A successful health check verifies the destination responds. Compare the visible state and revision or build with the observer's expected result. For a native result, use an explicit supported build path inside the worktree.

## Record only observed outcomes

| Evidence | Observed outcome |
| --- | --- |
| Build/revision, observation date, participant role, repository | Pending |
| Blocker title and reason, starting destination, elapsed seconds | Pending |
| Opened target and spoken VoiceOver title and reason | Pending |
| Queue order and membership as entries change | Pending |
| Participant's recognition of the stale preview and the failed check | Pending |
| Repeated setup, clarification rounds and cleanup uncertainty | Pending |

| Task | Expected revision/build, destination and state | Actual revision/build, destination and state | Supported? | Opened intended result without hunting for commands? | Elapsed time |
| --- | --- | --- | --- | --- | --- |
| Prototype | Pending | Pending | Pending | Pending | Pending |
| UI or copy change | Pending | Pending | Pending | Pending | Pending |
| Interaction | Pending | Pending | Pending | Pending | Pending |

- **TES-266** passes when the participant recognises the stale preview and the failed check and the observer records the baseline measurements.
- **TES-269** requires discovery of the next blocker in under five seconds across five sessions, plus the observed keyboard and audible VoiceOver checks.
- **TES-268** requires the intended result to open without hunting for commands in at least 90% of supported tasks. Record both the successes and the supported-case denominator. Report unsupported cases separately and record whether Workbench explained the limitation. Count each task once.

Use this record for actual participant observations. Automated fixtures establish behavior in the fixture. Keep private session transcripts and credentials out of the record.
