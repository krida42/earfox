# Test recordings

None of these recordings contain real people: every voice is synthetic.

- `dialogue-fr.m4a`: a 46 s dialogue between 2 macOS synthetic voices.
- `solo-fr`, `duo-court-fr`, `reunion3-fr`, `reunion4-fr`, `reunion6-fr`: 1, 2, 3, 4 and 6 speakers, in French.
  The voices were generated with OpenAI (gpt-4o-mini-tts) for Earfox's tests, from invented scripts.
  Each file comes with its ground truth (`*.truth.json`): who says what, and when.
- `duo-court-fr` is edited together from two of the voices in `reunion4-fr`. Voice A is deliberately quieter,
  as if it were far from the microphone.

Never add a real recording here. To test with one, keep it outside the repository and pass its path through
`TEST_RUNNER_EARFOX_PRIVATE_AUDIO` (see `LocalRobustnessTests.swift`).
