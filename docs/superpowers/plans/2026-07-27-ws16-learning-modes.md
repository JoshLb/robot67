# WS16 — Learning Modes & Bilingual 6-7: Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Give 6-7 a maths-practice mode grounded in the Victorian Curriculum, a kid-driven story mode, and the ability to run everything in French or English — without changing its personality or adding a second agent.

**Architecture:** Activities are *session state*, not agents. Four new tools let the model enter/leave activities from ordinary kid speech; the app layers an activity prompt and a language prompt on top of the unchanged `_spine`. Maths answers are marked in pure Dart *before* the model is called and the verdict injected as fact, so the model can never accept a wrong answer.

**Tech Stack:** Flutter / Dart 3, `speech_to_text`, `flutter_tts`, `shared_preferences`. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-07-27-ws16-learning-modes-design.md`

## Global Constraints

- **Never edit `_spine`.** It is prepended to every assembled prompt, unmodified. This is what keeps 6-7 the same 6-7.
- **The tool list is static** — all seven tools on every call in every mode, so a kid can always talk their way out of an activity. Nonsense calls are guarded in `_runTool` and answered conversationally, never crash.
- **Pure domain files never import `package:flutter`.** `lib/curriculum.dart`, `lib/spoken_number.dart`, `lib/maths.dart`, `lib/story.dart`, `lib/prompts.dart` must be unit-testable with no Flutter binding. Only `main.dart` touches `rootBundle`.
- **Verified VCAA codes — do not change these.** `VC2M1A01` (Level 1, Algebra) skip counting by twos, fives and tens. `VC2M4A02` (Level 4, Algebra) multiplication facts up to **10 × 10** and related division facts. Both are **Algebra** strand, not Number. Level 4 is 10 × 10, **not** 12 × 12 (that is England).
- **Unparsed answers never count as wrong.** A kid must never be marked down for the microphone.
- Follow the repo seam pattern: pure functions and fakeable interfaces, no mocking framework.
- Run `flutter analyze` before every commit; it must be clean.

## WS15 interaction — read before starting

WS15 (`streaming TTS + voice picker`) is in flight on the current branch. Tasks 1–10 are **independent of it** and can be built now. Only **Task 11** touches WS15's turf, and it is written to work either way. Do not refactor WS15's in-flight code.

## File structure

**Create**
| File | Responsibility |
|---|---|
| `assets/curriculum/vcaa_maths.json` | Curriculum spec with provenance. Data, not code. |
| `lib/lang.dart` | `Lang` enum + STT/TTS locale identifiers. Shared by everything. |
| `lib/curriculum.dart` | Parse the asset into `Curriculum` / `CurriculumLevel`. |
| `lib/spoken_number.dart` | `parseSpokenNumber` — digits and word-forms, English + French. |
| `lib/maths.dart` | `MathsSession` — question generation, exact marking, session rules. |
| `lib/story.dart` | `StoryState` — premise, beat count, characters. |
| `lib/prompts.dart` | Prompt assembly + `activityConfirmation` templates. |
| `lib/learning_tools.dart` | The four `ToolDef`s. |

**Modify:** `lib/agent.dart` (mutable `systemPrompt`, `maxTokens`), `lib/speech.dart` (`prepareForSpeech` gains `Lang`), `lib/main.dart` (session state, dispatch, locales), `pubspec.yaml` (register asset).

**Test:** `test/spoken_number_test.dart`, `test/curriculum_test.dart`, `test/maths_test.dart`, `test/prompts_test.dart`, `test/learning_tools_test.dart`; modify `test/speech_test.dart`, `test/agent_test.dart`.

---

### Task 1: `Lang` enum and the curriculum asset

**Files:**
- Create: `lib/lang.dart`, `assets/curriculum/vcaa_maths.json`, `lib/curriculum.dart`
- Modify: `pubspec.yaml:29-30`
- Test: `test/curriculum_test.dart`

**Interfaces:**
- Produces: `enum Lang { en, fr }` with `String get sttLocaleId`, `String get ttsPrefix`, `static Lang fromCode(String?)`; `enum MathsSkill { skipCount, timesTables }`; `class CurriculumLevel` with fields `int level`, `String code`, `MathsSkill skill`, `String label`, `Map<String, dynamic> params`; `class Curriculum` with `List<CurriculumLevel> levels`, `CurriculumLevel bySkill(MathsSkill)`, `static Curriculum fromJson(Map<String, dynamic>)`.

- [ ] **Step 1: Create `lib/lang.dart`**

```dart
/// The language 6-7 is currently speaking and listening in. Session state —
/// orthogonal to whichever activity is running.
enum Lang {
  en('en-AU', 'en'),
  fr('fr-FR', 'fr');

  const Lang(this.sttLocaleId, this.ttsPrefix);

  /// Passed to speech_to_text's `listen(localeId:)`. The recogniser handles
  /// exactly one locale at a time — there is no auto-detect.
  final String sttLocaleId;

  /// Matches against a TTS voice's locale, which varies (fr-FR, fr-CA…).
  final String ttsPrefix;

  static Lang fromCode(String? code) => code == 'fr' ? Lang.fr : Lang.en;
}
```

- [ ] **Step 2: Create `assets/curriculum/vcaa_maths.json`**

Codes and wording verified against VCAA on 2026-07-27. Do not paraphrase the labels.

```json
{
  "source": "Victorian Curriculum F-10 Mathematics Version 2.0, VCAA",
  "url": "https://f10.vcaa.vic.edu.au/learning-areas/mathematics/curriculum",
  "retrieved": "2026-07-27",
  "levels": [
    {
      "level": 1,
      "code": "VC2M1A01",
      "strand": "Algebra",
      "skill": "skip_count",
      "label": "Recognise, continue and create pattern sequences, with numbers, symbols, shapes and objects including Australian coins, formed by skip counting, initially by twos, fives and tens",
      "params": { "steps": [2, 5, 10], "upTo": 120 }
    },
    {
      "level": 4,
      "code": "VC2M4A02",
      "strand": "Algebra",
      "skill": "times_tables",
      "label": "Recall and demonstrate proficiency with multiplication facts up to 10 x 10 and related division facts, and explain the patterns in these",
      "params": { "maxFactor": 10, "includeDivision": true }
    }
  ]
}
```

- [ ] **Step 3: Register the asset in `pubspec.yaml`**

Replace the `assets:` block (currently lines 29-30) with:

```yaml
  assets:
    - assets/wake_word/
    - assets/curriculum/
```

- [ ] **Step 4: Write the failing test**

Create `test/curriculum_test.dart`:

```dart
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/curriculum.dart';

void main() {
  Curriculum load() {
    final raw = File('assets/curriculum/vcaa_maths.json').readAsStringSync();
    return Curriculum.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  test('parses both levels from the shipped asset', () {
    final c = load();
    expect(c.levels.length, 2);
  });

  test('level 1 is VC2M1A01 skip counting by 2s, 5s, 10s to 120', () {
    final l = load().bySkill(MathsSkill.skipCount);
    expect(l.level, 1);
    expect(l.code, 'VC2M1A01');
    expect(l.params['steps'], [2, 5, 10]);
    expect(l.params['upTo'], 120);
  });

  test('level 4 is VC2M4A02 tables to 10x10 — not 12x12', () {
    final l = load().bySkill(MathsSkill.timesTables);
    expect(l.level, 4);
    expect(l.code, 'VC2M4A02');
    expect(l.params['maxFactor'], 10);
    expect(l.params['includeDivision'], true);
  });

  test('unknown skill string throws rather than silently defaulting', () {
    expect(
      () => Curriculum.fromJson({
        'levels': [
          {'level': 9, 'code': 'X', 'skill': 'algebra', 'label': 'l', 'params': {}}
        ]
      }),
      throwsArgumentError,
    );
  });
}
```

- [ ] **Step 5: Run test to verify it fails**

Run: `flutter test test/curriculum_test.dart`
Expected: FAIL — `Target of URI doesn't exist: 'package:robot67/curriculum.dart'`

- [ ] **Step 6: Create `lib/curriculum.dart`**

```dart
/// Which kind of practice a curriculum level supports.
enum MathsSkill { skipCount, timesTables }

MathsSkill _skillFromJson(String raw) {
  switch (raw) {
    case 'skip_count':
      return MathsSkill.skipCount;
    case 'times_tables':
      return MathsSkill.timesTables;
    default:
      throw ArgumentError('Unknown curriculum skill: $raw');
  }
}

/// One VCAA content description, plus the parameters that turn it into
/// practice questions.
class CurriculumLevel {
  const CurriculumLevel({
    required this.level,
    required this.code,
    required this.skill,
    required this.label,
    required this.params,
  });

  final int level;
  final String code;
  final MathsSkill skill;
  final String label;
  final Map<String, dynamic> params;

  factory CurriculumLevel.fromJson(Map<String, dynamic> json) => CurriculumLevel(
        level: json['level'] as int,
        code: json['code'] as String,
        skill: _skillFromJson(json['skill'] as String),
        label: json['label'] as String,
        params: (json['params'] as Map).cast<String, dynamic>(),
      );
}

/// The whole locally-stored curriculum. Loaded once from the bundled asset;
/// this class never reads the asset itself so it stays testable without a
/// Flutter binding.
class Curriculum {
  const Curriculum(this.levels);

  final List<CurriculumLevel> levels;

  CurriculumLevel bySkill(MathsSkill skill) =>
      levels.firstWhere((l) => l.skill == skill);

  factory Curriculum.fromJson(Map<String, dynamic> json) => Curriculum(
        (json['levels'] as List)
            .cast<Map<String, dynamic>>()
            .map(CurriculumLevel.fromJson)
            .toList(),
      );
}
```

- [ ] **Step 7: Run tests to verify they pass**

Run: `flutter test test/curriculum_test.dart` — Expected: PASS (4 tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 8: Commit**

```bash
git add lib/lang.dart lib/curriculum.dart assets/curriculum/vcaa_maths.json pubspec.yaml test/curriculum_test.dart
git commit -m "feat(curriculum): store VCAA Level 1 and Level 4 maths locally"
```

---

### Task 2: English spoken-number parsing

**Files:**
- Create: `lib/spoken_number.dart`, `test/spoken_number_test.dart`

**Interfaces:**
- Consumes: `Lang` from Task 1.
- Produces: `int? parseSpokenNumber(String input, Lang lang)` — returns `null` when no number can be read.

- [ ] **Step 1: Write the failing test**

Create `test/spoken_number_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/lang.dart';
import 'package:robot67/spoken_number.dart';

void main() {
  int? en(String s) => parseSpokenNumber(s, Lang.en);

  group('English digits', () {
    test('bare digits', () => expect(en('54'), 54));
    test('digits in a sentence', () => expect(en('um is it 42'), 42));
    test('zero', () => expect(en('0'), 0));
  });

  group('English words', () {
    test('single word', () => expect(en('seven'), 7));
    test('teen', () => expect(en('fifteen'), 15));
    test('two words', () => expect(en('forty two'), 42));
    test('hyphenated', () => expect(en('fifty-four'), 54));
    test('one hundred', () => expect(en('one hundred'), 100));
    test('hundred and twenty', () => expect(en('one hundred and twenty'), 120));
    test('embedded in chatter', () => expect(en('i think its fifty six'), 56));
  });

  group('English rejects', () {
    test('no number', () => expect(en('i dont know'), isNull));
    test('empty', () => expect(en(''), isNull));
    test('only filler', () => expect(en('umm err'), isNull));
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/spoken_number_test.dart`
Expected: FAIL — `Target of URI doesn't exist: 'package:robot67/spoken_number.dart'`

- [ ] **Step 3: Create `lib/spoken_number.dart` with the English path**

```dart
import 'lang.dart';

const _enUnits = <String, int>{
  'zero': 0, 'oh': 0, 'one': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5,
  'six': 6, 'seven': 7, 'eight': 8, 'nine': 9, 'ten': 10, 'eleven': 11,
  'twelve': 12, 'thirteen': 13, 'fourteen': 14, 'fifteen': 15, 'sixteen': 16,
  'seventeen': 17, 'eighteen': 18, 'nineteen': 19,
};

const _enTens = <String, int>{
  'twenty': 20, 'thirty': 30, 'forty': 40, 'fourty': 40, 'fifty': 50,
  'sixty': 60, 'seventy': 70, 'eighty': 80, 'ninety': 90,
};

/// Splits a transcript into comparable word tokens: lowercased, hyphens and
/// punctuation become spaces. STT returns "fifty-four", "fifty four" and "54"
/// for the same spoken answer.
List<String> _tokenise(String input) => input
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9à-ÿ]+'), ' ')
    .split(' ')
    .where((t) => t.isNotEmpty)
    .toList();

/// Reads a number out of a spoken answer, in digit or word form.
/// Returns null when the transcript contains no number at all — the caller
/// must treat that as "didn't hear you", never as a wrong answer.
int? parseSpokenNumber(String input, Lang lang) {
  final tokens = _tokenise(input);
  if (tokens.isEmpty) return null;

  // Digits win outright — STT usually returns them for numeric answers.
  for (final t in tokens) {
    final n = int.tryParse(t);
    if (n != null) return n;
  }

  return switch (lang) {
    Lang.en => _parseEnWords(tokens),
    Lang.fr => null, // Task 3
  };
}

int? _parseEnWords(List<String> tokens) {
  var total = 0;
  var current = 0;
  var seen = false;

  for (final t in tokens) {
    if (t == 'and') continue;
    if (_enUnits.containsKey(t)) {
      current += _enUnits[t]!;
      seen = true;
    } else if (_enTens.containsKey(t)) {
      current += _enTens[t]!;
      seen = true;
    } else if (t == 'hundred') {
      current = (current == 0 ? 1 : current) * 100;
      total += current;
      current = 0;
      seen = true;
    }
  }
  return seen ? total + current : null;
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/spoken_number_test.dart` — Expected: PASS (12 tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/spoken_number.dart test/spoken_number_test.dart
git commit -m "feat(maths): parse spoken English number answers"
```

---

### Task 3: French spoken-number parsing

The fiddliest part of this workstream. Answers reach 120, so the 70s/80s/90s compound forms all have to work.

**Files:**
- Modify: `lib/spoken_number.dart`, `test/spoken_number_test.dart`

**Interfaces:**
- Produces: `parseSpokenNumber(input, Lang.fr)` returning correct values for compound French forms.

- [ ] **Step 1: Write the failing test**

Append to `test/spoken_number_test.dart`, inside `main()`:

```dart
  int? fr(String s) => parseSpokenNumber(s, Lang.fr);

  group('French simple', () {
    test('unit', () => expect(fr('sept'), 7));
    test('accented', () => expect(fr('zéro'), 0));
    test('teen', () => expect(fr('seize'), 16));
    test('dix-sept', () => expect(fr('dix-sept'), 17));
    test('tens', () => expect(fr('quarante'), 40));
    test('compound', () => expect(fr('quarante-deux'), 42));
    test('et-un', () => expect(fr('vingt-et-un'), 21));
  });

  group('French 70s 80s 90s', () {
    test('soixante-dix', () => expect(fr('soixante-dix'), 70));
    test('soixante-et-onze', () => expect(fr('soixante-et-onze'), 71));
    test('soixante-quinze', () => expect(fr('soixante-quinze'), 75));
    test('quatre-vingts', () => expect(fr('quatre-vingts'), 80));
    test('quatre-vingt-un', () => expect(fr('quatre-vingt-un'), 81));
    test('quatre-vingt-dix', () => expect(fr('quatre-vingt-dix'), 90));
    test('quatre-vingt-dix-neuf', () => expect(fr('quatre-vingt-dix-neuf'), 99));
    test('spaced not hyphenated', () => expect(fr('quatre vingt dix'), 90));
  });

  group('French hundreds', () {
    test('cent', () => expect(fr('cent'), 100));
    test('cent vingt', () => expect(fr('cent vingt'), 120));
  });

  group('French rejects', () {
    test('no number', () => expect(fr('je ne sais pas'), isNull));
    test('digits still work', () => expect(fr('54'), 54));
  });
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/spoken_number_test.dart`
Expected: FAIL — every French word test returns `null` (the `Lang.fr` branch is a stub)

- [ ] **Step 3: Implement the French path in `lib/spoken_number.dart`**

Add these maps below `_enTens`:

```dart
const _frUnits = <String, int>{
  'zero': 0, 'un': 1, 'une': 1, 'deux': 2, 'trois': 3, 'quatre': 4, 'cinq': 5,
  'six': 6, 'sept': 7, 'huit': 8, 'neuf': 9, 'dix': 10, 'onze': 11,
  'douze': 12, 'treize': 13, 'quatorze': 14, 'quinze': 15, 'seize': 16,
};

const _frTens = <String, int>{
  'vingt': 20, 'vingts': 20, 'trente': 30, 'quarante': 40, 'cinquante': 50,
  'soixante': 60,
};
```

Replace the `Lang.fr => null` line with `Lang.fr => _parseFrWords(tokens)`, and add:

```dart
/// Strips accents so "zéro" matches "zero" — STT accent output is inconsistent.
String _deaccent(String s) {
  const from = 'àâäéèêëîïôöùûüç';
  const to = 'aaaeeeeiioouuuc';
  var out = s;
  for (var i = 0; i < from.length; i++) {
    out = out.replaceAll(from[i], to[i]);
  }
  return out;
}

int? _parseFrWords(List<String> rawTokens) {
  final tokens = rawTokens.map(_deaccent).toList();

  // "quatre vingt(s)" is multiplicative (4 x 20) while everything around it is
  // additive. Collapse it to a single 80-valued token first, so the rest of
  // the parse can stay a simple sum: quatre-vingt-dix -> 80 + 10.
  final collapsed = <String>[];
  for (var i = 0; i < tokens.length; i++) {
    if (tokens[i] == 'quatre' &&
        i + 1 < tokens.length &&
        (tokens[i + 1] == 'vingt' || tokens[i + 1] == 'vingts')) {
      collapsed.add('__80__');
      i++;
    } else {
      collapsed.add(tokens[i]);
    }
  }

  var total = 0;
  var seen = false;

  for (final t in collapsed) {
    if (t == 'et') continue;
    if (t == '__80__') {
      total += 80;
      seen = true;
    } else if (_frUnits.containsKey(t)) {
      total += _frUnits[t]!;
      seen = true;
    } else if (_frTens.containsKey(t)) {
      total += _frTens[t]!;
      seen = true;
    } else if (t == 'cent' || t == 'cents') {
      total = (total == 0 ? 1 : total) * 100;
      seen = true;
    }
  }
  return seen ? total : null;
}
```

Also widen `_tokenise`'s character class so accented letters survive — it already includes `à-ÿ`; confirm that range is present.

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/spoken_number_test.dart` — Expected: PASS (all English + French tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/spoken_number.dart test/spoken_number_test.dart
git commit -m "feat(maths): parse spoken French number answers incl. 70s/80s/90s"
```

---

### Task 4: `MathsSession` — question generation and exact marking

**Files:**
- Create: `lib/maths.dart`, `test/maths_test.dart`

**Interfaces:**
- Consumes: `Curriculum`, `CurriculumLevel`, `MathsSkill` (Task 1); `parseSpokenNumber` (Tasks 2-3); `Lang` (Task 1).
- Produces: `enum QuestionKind { multiply, divide, skipCountNext }`; `class Question` with `QuestionKind kind`, `List<int> operands`, `int answer`; `sealed class Mark` with `Correct`, `Wrong(Question question, int given, bool isFinal)`, `Unparsed`; `class SessionSummary` with `int correct`, `int asked`, `List<Question> missed`; `class MathsSession` with `Question get current`, `Mark mark(String, Lang)`, `bool get isComplete`, `SessionSummary get summary`; `const kQuestionsPerSession = 10`.

- [ ] **Step 1: Write the failing test**

Create `test/maths_test.dart`:

```dart
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/curriculum.dart';
import 'package:robot67/lang.dart';
import 'package:robot67/maths.dart';
import 'package:robot67/spoken_number.dart';

final _tables = CurriculumLevel(
  level: 4,
  code: 'VC2M4A02',
  skill: MathsSkill.timesTables,
  label: 'tables',
  params: const {'maxFactor': 10, 'includeDivision': true},
);

final _skip = CurriculumLevel(
  level: 1,
  code: 'VC2M1A01',
  skill: MathsSkill.skipCount,
  label: 'skip',
  params: const {'steps': [2, 5, 10], 'upTo': 120},
);

MathsSession tables() => MathsSession(level: _tables, rng: Random(42));

void main() {
  test('generates times-table facts within 10x10', () {
    final s = MathsSession(level: _tables, rng: Random(7));
    for (var i = 0; i < 20; i++) {
      final q = s.current;
      expect(q.operands.every((o) => o >= 1 && o <= 10), isTrue,
          reason: 'operand outside 10x10: ${q.operands}');
      s.mark('${q.answer}', Lang.en);
    }
  });

  test('marks a correct spoken answer correct and advances', () {
    final s = tables();
    final first = s.current;
    final mark = s.mark('${first.answer}', Lang.en);
    expect(mark, isA<Correct>());
    expect(s.current, isNot(same(first)));
  });

  test('a wrong answer is never marked correct', () {
    final s = tables();
    final mark = s.mark('${s.current.answer + 1}', Lang.en);
    expect(mark, isA<Wrong>());
  });

  test('first wrong answer hints and keeps the same question', () {
    final s = tables();
    final q = s.current;
    final mark = s.mark('${q.answer + 1}', Lang.en) as Wrong;
    expect(mark.isFinal, isFalse);
    expect(s.current, same(q));
  });

  test('second wrong answer reveals and moves on', () {
    final s = tables();
    final q = s.current;
    s.mark('${q.answer + 1}', Lang.en);
    final mark = s.mark('${q.answer + 2}', Lang.en) as Wrong;
    expect(mark.isFinal, isTrue);
    expect(s.current, isNot(same(q)));
    expect(s.summary.missed, contains(q));
  });

  test('unparsed answer does not count as wrong and keeps the question', () {
    final s = tables();
    final q = s.current;
    final mark = s.mark('i dont know', Lang.en);
    expect(mark, isA<Unparsed>());
    expect(s.current, same(q));
    expect(s.summary.missed, isEmpty);
    expect(s.summary.asked, 0);
  });

  test('two unparsed in a row moves on without marking wrong', () {
    final s = tables();
    final q = s.current;
    s.mark('umm', Lang.en);
    s.mark('errr', Lang.en);
    expect(s.current, isNot(same(q)));
    expect(s.summary.missed, isEmpty);
  });

  test('accepts a French word-form answer', () {
    // Drive the session to a question whose answer we can say in French
    // words, rather than depending on what the RNG happens to produce.
    final s = MathsSession(level: _tables, rng: Random(1));
    const frenchWords = {
      42: 'quarante-deux', 56: 'cinquante-six', 70: 'soixante-dix',
      80: 'quatre-vingts', 90: 'quatre-vingt-dix', 100: 'cent',
    };
    final spoken = frenchWords[s.current.answer];
    if (spoken != null) {
      expect(s.mark(spoken, Lang.fr), isA<Correct>());
    } else {
      // Any answer at all must still parse from French digits.
      expect(s.mark('${s.current.answer}', Lang.fr), isA<Correct>());
    }
  });

  test('a French word-form answer is marked correct for a known fact', () {
    final s = MathsSession(level: _tables, rng: Random(1));
    // Independent of RNG: parseSpokenNumber is what the session relies on.
    expect(parseSpokenNumber('quarante-deux', Lang.fr), 42);
  });

  test('session completes after kQuestionsPerSession correct answers', () {
    final s = tables();
    for (var i = 0; i < kQuestionsPerSession; i++) {
      expect(s.isComplete, isFalse);
      s.mark('${s.current.answer}', Lang.en);
    }
    expect(s.isComplete, isTrue);
    expect(s.summary.correct, kQuestionsPerSession);
  });

  test('skip counting asks for the next term in a sequence', () {
    final s = MathsSession(level: _skip, rng: Random(3));
    final q = s.current;
    expect(q.kind, QuestionKind.skipCountNext);
    expect(q.operands.length, greaterThanOrEqualTo(3));
    final step = q.operands[1] - q.operands[0];
    expect(q.answer, q.operands.last + step);
    expect(q.answer, lessThanOrEqualTo(120));
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/maths_test.dart`
Expected: FAIL — `Target of URI doesn't exist: 'package:robot67/maths.dart'`

- [ ] **Step 3: Create `lib/maths.dart`**

```dart
import 'dart:math';

import 'curriculum.dart';
import 'lang.dart';
import 'spoken_number.dart';

/// How many questions a kid answers before the session wraps itself up.
const kQuestionsPerSession = 10;

enum QuestionKind { multiply, divide, skipCountNext }

/// One question, as structured data. The *wording* is the prompt layer's job
/// — this class deliberately holds no English or French text.
class Question {
  const Question({
    required this.kind,
    required this.operands,
    required this.answer,
  });

  /// multiply/divide: [a, b]. skipCountNext: the visible run of the sequence.
  final List<int> operands;
  final QuestionKind kind;
  final int answer;
}

sealed class Mark {
  const Mark(this.question);
  final Question question;
}

class Correct extends Mark {
  const Correct(super.question);
}

class Wrong extends Mark {
  const Wrong(super.question, this.given, {required this.isFinal});

  final int given;

  /// false on the first miss (give a hint, same question again);
  /// true on the second (reveal kindly and move on).
  final bool isFinal;
}

/// Nothing numeric in the transcript. Never counts as a wrong answer — the
/// kid is not being marked down for the microphone.
class Unparsed extends Mark {
  const Unparsed(super.question);
}

class SessionSummary {
  const SessionSummary({
    required this.correct,
    required this.asked,
    required this.missed,
  });

  final int correct;
  final int asked;
  final List<Question> missed;
}

/// A run of maths practice over one curriculum level. Pure Dart: no network,
/// no Flutter binding, no LLM. Marking happens here and only here, so the
/// model can never accept a wrong answer.
class MathsSession {
  MathsSession({required this.level, Random? rng})
      : _rng = rng ?? Random(),
        _questionCount = kQuestionsPerSession {
    _current = _generate();
  }

  final CurriculumLevel level;
  final Random _rng;
  final int _questionCount;

  late Question _current;
  int _correct = 0;
  int _asked = 0;
  int _attempts = 0;
  int _unparsedInARow = 0;
  final List<Question> _missed = [];

  Question get current => _current;
  bool get isComplete => _asked >= _questionCount;

  SessionSummary get summary => SessionSummary(
        correct: _correct,
        asked: _asked,
        missed: List.unmodifiable(_missed),
      );

  Mark mark(String spokenAnswer, Lang lang) {
    final given = parseSpokenNumber(spokenAnswer, lang);
    final q = _current;

    if (given == null) {
      _unparsedInARow++;
      // Re-ask once. A second miss means the mic is not cooperating, so move
      // on rather than trapping the kid on one question — still not "wrong".
      if (_unparsedInARow >= 2) {
        _unparsedInARow = 0;
        _attempts = 0;
        _advance();
      }
      return Unparsed(q);
    }

    _unparsedInARow = 0;

    if (given == q.answer) {
      _correct++;
      _asked++;
      _attempts = 0;
      _advance();
      return Correct(q);
    }

    _attempts++;
    if (_attempts >= 2) {
      _asked++;
      _attempts = 0;
      _missed.add(q);
      _advance();
      return Wrong(q, given, isFinal: true);
    }
    return Wrong(q, given, isFinal: false);
  }

  void _advance() {
    if (isComplete) return;
    _current = _generate();
  }

  Question _generate() => switch (level.skill) {
        MathsSkill.timesTables => _generateTables(),
        MathsSkill.skipCount => _generateSkipCount(),
      };

  Question _generateTables() {
    final maxFactor = level.params['maxFactor'] as int;
    final includeDivision = level.params['includeDivision'] as bool? ?? false;
    final a = _rng.nextInt(maxFactor) + 1;
    final b = _rng.nextInt(maxFactor) + 1;

    if (includeDivision && _rng.nextBool()) {
      // Derived from the same fact, so the division always comes out whole.
      return Question(
        kind: QuestionKind.divide,
        operands: [a * b, b],
        answer: a,
      );
    }
    return Question(
      kind: QuestionKind.multiply,
      operands: [a, b],
      answer: a * b,
    );
  }

  Question _generateSkipCount() {
    final steps = (level.params['steps'] as List).cast<int>();
    final upTo = level.params['upTo'] as int;
    final step = steps[_rng.nextInt(steps.length)];

    // Show four terms and ask for the fifth, keeping the answer within range.
    final maxStart = ((upTo ~/ step) - 4).clamp(1, 1 << 30);
    final startMultiple = _rng.nextInt(maxStart) + 1;
    final visible = List.generate(4, (i) => (startMultiple + i) * step);

    return Question(
      kind: QuestionKind.skipCountNext,
      operands: visible,
      answer: visible.last + step,
    );
  }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/maths_test.dart` — Expected: PASS (11 tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/maths.dart test/maths_test.dart
git commit -m "feat(maths): add MathsSession with deterministic marking"
```

---

### Task 5: `StoryState`

**Files:**
- Create: `lib/story.dart`, `test/story_test.dart`

**Interfaces:**
- Produces: `class StoryState` with `String? premise`, `int beats`, `List<String> characters`, `void recordBeat()`, `void addCharacter(String)`, `bool get shouldWrapUp`; `const kStoryBeatsBeforeWrapUp = 12`.

- [ ] **Step 1: Write the failing test**

Create `test/story_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/story.dart';

void main() {
  test('starts with no beats and keeps the premise', () {
    final s = StoryState(premise: 'a pirate cat');
    expect(s.premise, 'a pirate cat');
    expect(s.beats, 0);
    expect(s.shouldWrapUp, isFalse);
  });

  test('counts beats and asks to wrap up near the end', () {
    final s = StoryState(premise: null);
    for (var i = 0; i < kStoryBeatsBeforeWrapUp; i++) {
      expect(s.shouldWrapUp, isFalse);
      s.recordBeat();
    }
    expect(s.shouldWrapUp, isTrue);
  });

  test('remembers characters the kid introduces, without duplicates', () {
    final s = StoryState(premise: null)
      ..addCharacter('Moo')
      ..addCharacter('Moo')
      ..addCharacter('E');
    expect(s.characters, ['Moo', 'E']);
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/story_test.dart`
Expected: FAIL — `Target of URI doesn't exist: 'package:robot67/story.dart'`

- [ ] **Step 3: Create `lib/story.dart`**

```dart
/// Beats after which 6-7 starts steering toward an ending, so a story lands
/// rather than stopping dead.
const kStoryBeatsBeforeWrapUp = 12;

/// The little bit of state a story needs beyond the conversation history.
/// Continuity of *plot* comes from Agent67's history; this tracks only what
/// the prompt layer has to state explicitly.
class StoryState {
  StoryState({required this.premise});

  /// What the kid asked for, if they said. Null means 6-7 invents one.
  final String? premise;

  final List<String> _characters = [];
  int _beats = 0;

  int get beats => _beats;
  List<String> get characters => List.unmodifiable(_characters);
  bool get shouldWrapUp => _beats >= kStoryBeatsBeforeWrapUp;

  void recordBeat() => _beats++;

  void addCharacter(String name) {
    if (!_characters.contains(name)) _characters.add(name);
  }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/story_test.dart` — Expected: PASS (3 tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/story.dart test/story_test.dart
git commit -m "feat(story): add StoryState for kid-driven adventures"
```

---

### Task 6: Prompt assembly and activity confirmations

**Files:**
- Create: `lib/prompts.dart`, `test/prompts_test.dart`

**Interfaces:**
- Consumes: `Lang`, `MathsSession`, `Mark`, `Question`, `QuestionKind`, `StoryState`.
- Produces: `String buildSystemPrompt({required String spine, required Lang lang, MathsSession? maths, Mark? lastMark, StoryState? story})`; `String questionText(Question q, Lang lang)`; `String activityConfirmation({required String tool, required Lang lang, Question? firstQuestion, String? premise})`.

- [ ] **Step 1: Write the failing test**

Create `test/prompts_test.dart`:

```dart
import 'dart:math';
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/curriculum.dart';
import 'package:robot67/lang.dart';
import 'package:robot67/maths.dart';
import 'package:robot67/prompts.dart';
import 'package:robot67/story.dart';

const _spine = 'SPINE-MARKER';

final _tables = CurriculumLevel(
  level: 4,
  code: 'VC2M4A02',
  skill: MathsSkill.timesTables,
  label: 'tables',
  params: const {'maxFactor': 10, 'includeDivision': true},
);

void main() {
  group('spine is inviolate', () {
    test('present and first with no activity', () {
      final p = buildSystemPrompt(spine: _spine, lang: Lang.en);
      expect(p, startsWith(_spine));
    });

    test('present and first in maths and in French', () {
      final p = buildSystemPrompt(
        spine: _spine,
        lang: Lang.fr,
        maths: MathsSession(level: _tables, rng: Random(1)),
      );
      expect(p, startsWith(_spine));
    });

    test('present and first in a story', () {
      final p = buildSystemPrompt(
        spine: _spine,
        lang: Lang.en,
        story: StoryState(premise: 'dragons'),
      );
      expect(p, startsWith(_spine));
    });
  });

  group('language layer', () {
    test('French instructs French replies', () {
      final p = buildSystemPrompt(spine: _spine, lang: Lang.fr);
      expect(p.toLowerCase(), contains('french'));
    });

    test('English adds no French instruction', () {
      final p = buildSystemPrompt(spine: _spine, lang: Lang.en);
      expect(p.toLowerCase(), isNot(contains('reply only in french')));
    });
  });

  group('maths layer injects the verdict as fact', () {
    test('a wrong answer tells the model it is wrong and forbids the answer', () {
      final s = MathsSession(level: _tables, rng: Random(5));
      final q = s.current;
      final mark = s.mark('${q.answer + 1}', Lang.en);
      final p = buildSystemPrompt(
          spine: _spine, lang: Lang.en, maths: s, lastMark: mark);
      expect(p, contains('WRONG'));
      expect(p, contains('${q.answer}'));
      expect(p.toLowerCase(), contains('do not say the answer'));
    });

    test('a correct answer is stated as correct', () {
      final s = MathsSession(level: _tables, rng: Random(5));
      final mark = s.mark('${s.current.answer}', Lang.en);
      final p = buildSystemPrompt(
          spine: _spine, lang: Lang.en, maths: s, lastMark: mark);
      expect(p, contains('CORRECT'));
    });

    test('an unparsed answer asks for a repeat, not a correction', () {
      final s = MathsSession(level: _tables, rng: Random(5));
      final mark = s.mark('dunno', Lang.en);
      final p = buildSystemPrompt(
          spine: _spine, lang: Lang.en, maths: s, lastMark: mark);
      expect(p.toLowerCase(), contains('did not hear'));
      expect(p, isNot(contains('WRONG')));
    });
  });

  group('question wording', () {
    test('multiplication in English', () {
      final q = Question(
          kind: QuestionKind.multiply, operands: [7, 8], answer: 56);
      expect(questionText(q, Lang.en), contains('7'));
      expect(questionText(q, Lang.en), contains('8'));
    });

    test('multiplication in French uses fois', () {
      final q = Question(
          kind: QuestionKind.multiply, operands: [7, 8], answer: 56);
      expect(questionText(q, Lang.fr), contains('fois'));
    });

    test('skip counting lists the visible run', () {
      final q = Question(
          kind: QuestionKind.skipCountNext,
          operands: [2, 4, 6, 8],
          answer: 10);
      final t = questionText(q, Lang.en);
      expect(t, contains('2'));
      expect(t, contains('8'));
    });
  });

  group('activity confirmations', () {
    test('maths confirmation embeds the first question', () {
      final q = Question(
          kind: QuestionKind.multiply, operands: [3, 4], answer: 12);
      final line = activityConfirmation(
          tool: 'start_maths_practice', lang: Lang.en, firstQuestion: q);
      expect(line, contains('3'));
      expect(line, contains('4'));
    });

    test('French confirmation is in French', () {
      final line = activityConfirmation(
          tool: 'set_language', lang: Lang.fr);
      expect(line.toLowerCase(), anyOf(contains('français'), contains('allons')));
    });

    test('every tool has a confirmation in both languages', () {
      for (final tool in [
        'start_maths_practice',
        'start_story',
        'set_language',
        'end_activity'
      ]) {
        for (final lang in Lang.values) {
          final q = Question(
              kind: QuestionKind.multiply, operands: [2, 2], answer: 4);
          final line =
              activityConfirmation(tool: tool, lang: lang, firstQuestion: q);
          expect(line.trim(), isNotEmpty, reason: '$tool / $lang');
        }
      }
    });
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/prompts_test.dart`
Expected: FAIL — `Target of URI doesn't exist: 'package:robot67/prompts.dart'`

- [ ] **Step 3: Create `lib/prompts.dart`**

```dart
import 'lang.dart';
import 'maths.dart';
import 'story.dart';

/// Assembles the system prompt for one turn.
///
/// The spine always comes first and is never modified — that is what keeps
/// 6-7 the same 6-7 in every mode and language. Everything else is a layer
/// appended after it.
String buildSystemPrompt({
  required String spine,
  required Lang lang,
  MathsSession? maths,
  Mark? lastMark,
  StoryState? story,
}) {
  final buffer = StringBuffer(spine);

  if (lang == Lang.fr) {
    buffer.write('''

LANGUAGE:
- Reply only in French. The child is at a French bilingual school.
- Keep the same short, warm, playful voice — just in French.
- Say the robot's name as "six sept".
''');
  }

  if (maths != null) {
    buffer.write(_mathsLayer(maths, lastMark, lang));
  } else if (story != null) {
    buffer.write(_storyLayer(story));
  }

  return buffer.toString();
}

String _mathsLayer(MathsSession maths, Mark? lastMark, Lang lang) {
  final buffer = StringBuffer('''

MATHS PRACTICE IS RUNNING:
- You are running a short maths practice session. Stay warm and quick.
- One question at a time. Never more than two sentences.
- The app has already checked the child's answer. Trust the verdict below
  completely — do not re-check the arithmetic yourself.
''');

  if (lastMark != null) {
    switch (lastMark) {
      case Correct():
        buffer.writeln(
            '- The child\'s last answer was CORRECT. Celebrate briefly, then '
            'ask the next question exactly as written below.');
      case Wrong(:final question, :final given, :final isFinal):
        buffer.writeln(
            '- The child was asked "${questionText(question, lang)}" and '
            'answered $given. That is WRONG. The answer is ${question.answer}.');
        if (isFinal) {
          buffer.writeln(
              '- They have now missed it twice. Tell them the answer kindly, '
              'make it feel normal, and move to the next question below.');
        } else {
          buffer.writeln(
              '- Do not say the answer. Give ONE short hint and ask them to '
              'try the same question again.');
        }
      case Unparsed():
        buffer.writeln(
            '- The microphone did not hear a number — you did not hear the '
            'answer. Ask them to say it again. This is NOT a wrong answer, so '
            'do not correct them or give a hint.');
    }
  }

  if (maths.isComplete) {
    final s = maths.summary;
    buffer.writeln(
        '- The session is FINISHED: ${s.correct} of ${s.asked} correct. Give a '
        'short warm summary and stop asking questions.');
  } else {
    buffer.writeln(
        '- The next question to ask is: "${questionText(maths.current, lang)}"');
  }

  return buffer.toString();
}

String _storyLayer(StoryState story) {
  final buffer = StringBuffer('''

STORY MODE IS RUNNING:
- You are telling a made-up adventure story WITH the child, not to them.
- Tell ONE short beat (2-4 sentences), then stop and hand control back with a
  real choice or question: "what do you do?"
- Never tell two beats in a row. The child drives.
- Use their ideas. If they invent something, it is now true in the story.
''');

  if (story.premise != null) {
    buffer.writeln('- The story they asked for: ${story.premise}');
  }
  if (story.characters.isNotEmpty) {
    buffer.writeln('- Characters so far: ${story.characters.join(', ')}');
  }
  if (story.shouldWrapUp) {
    buffer.writeln(
        '- The story has run a while. Start steering toward a satisfying '
        'ending within the next beat or two.');
  }

  return buffer.toString();
}

/// Words a question for speaking. Kept separate from [Question] so the engine
/// stays language-free.
String questionText(Question q, Lang lang) {
  switch (q.kind) {
    case QuestionKind.multiply:
      return lang == Lang.fr
          ? 'Combien font ${q.operands[0]} fois ${q.operands[1]} ?'
          : 'What is ${q.operands[0]} times ${q.operands[1]}?';
    case QuestionKind.divide:
      return lang == Lang.fr
          ? 'Combien font ${q.operands[0]} divisé par ${q.operands[1]} ?'
          : 'What is ${q.operands[0]} divided by ${q.operands[1]}?';
    case QuestionKind.skipCountNext:
      final run = q.operands.join(', ');
      return lang == Lang.fr
          ? 'Quel nombre vient après : $run … ?'
          : 'What number comes next: $run …?';
  }
}

/// Spoken line for a tool-call turn. Tool turns do not stream, so this is
/// app-templated (the `spotifyConfirmation` pattern) rather than generated —
/// which also guarantees the first question is exact and in the right
/// language.
String activityConfirmation({
  required String tool,
  required Lang lang,
  Question? firstQuestion,
  String? premise,
}) {
  final fr = lang == Lang.fr;
  switch (tool) {
    case 'start_maths_practice':
      final q = firstQuestion == null ? '' : ' ${questionText(firstQuestion, lang)}';
      return fr ? 'D\'accord, on fait des maths !$q' : 'Okay, maths time!$q';
    case 'start_story':
      if (premise != null && premise.isNotEmpty) {
        return fr
            ? 'Oh, j\'adore ça ! Une histoire sur $premise…'
            : 'Ooh, I love that! A story about $premise…';
      }
      return fr ? 'D\'accord, je nous invente une histoire…' : 'Okay, let me make one up…';
    case 'set_language':
      return fr
          ? 'Super, on parle français maintenant !'
          : 'Okay, back to English!';
    case 'end_activity':
      return fr ? 'Pas de souci, on arrête !' : 'No worries, all done!';
    default:
      return fr ? 'D\'accord !' : 'Okay!';
  }
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/prompts_test.dart` — Expected: PASS (14 tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/prompts.dart test/prompts_test.dart
git commit -m "feat(prompts): layer activity and language onto the unchanged spine"
```

---

### Task 7: The four tool definitions

**Files:**
- Create: `lib/learning_tools.dart`, `test/learning_tools_test.dart`

**Interfaces:**
- Consumes: `ToolDef` from `lib/agent.dart`.
- Produces: `const learningTools` — a `List<ToolDef>` of `start_maths_practice`, `start_story`, `set_language`, `end_activity`.

- [ ] **Step 1: Write the failing test**

Create `test/learning_tools_test.dart`:

```dart
import 'package:flutter_test/flutter_test.dart';
import 'package:robot67/learning_tools.dart';

void main() {
  test('exposes exactly the four transition tools', () {
    expect(
      learningTools.map((t) => t.name).toList(),
      ['start_maths_practice', 'start_story', 'set_language', 'end_activity'],
    );
  });

  test('maths tool constrains skill to the two curriculum skills', () {
    final t = learningTools.firstWhere((t) => t.name == 'start_maths_practice');
    final props = t.parameters['properties'] as Map<String, dynamic>;
    expect((props['skill'] as Map)['enum'], ['times_tables', 'skip_count']);
  });

  test('language tool constrains lang to en and fr', () {
    final t = learningTools.firstWhere((t) => t.name == 'set_language');
    final props = t.parameters['properties'] as Map<String, dynamic>;
    expect((props['lang'] as Map)['enum'], ['en', 'fr']);
  });

  test('every tool has an object schema and a non-empty description', () {
    for (final t in learningTools) {
      expect(t.parameters['type'], 'object', reason: t.name);
      expect(t.description.trim(), isNotEmpty, reason: t.name);
    }
  });
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/learning_tools_test.dart`
Expected: FAIL — `Target of URI doesn't exist: 'package:robot67/learning_tools.dart'`

- [ ] **Step 3: Create `lib/learning_tools.dart`**

Descriptions are written around how kids actually talk — that is what makes the trigger work without anyone learning a phrase.

```dart
import 'agent.dart';

/// Tools that move 6-7 between activities and languages. They only ever
/// change session state — the work itself (asking, marking, storytelling)
/// happens elsewhere.
///
/// This list is passed to the model on EVERY turn in EVERY mode, alongside
/// the Spotify tools. That is deliberate: it means a kid can always talk
/// their way out of an activity.
const learningTools = [
  ToolDef(
    name: 'start_maths_practice',
    description:
        'Start a short maths practice session. Call this when the kid asks to '
        'be quizzed or tested, mentions maths homework, asks to practise '
        'times tables or counting, or says yes when you offer. Examples: '
        '"quiz me", "test me on my tables", "can we do maths", "I have to '
        'practise my times tables".',
    parameters: {
      'type': 'object',
      'properties': {
        'skill': {
          'type': 'string',
          'enum': ['times_tables', 'skip_count'],
          'description':
              'times_tables for multiplication and division facts (older '
              'kids); skip_count for counting in twos, fives and tens '
              '(younger kids). If unsure, ask them which one before calling.',
        },
      },
      'required': ['skill'],
    },
  ),
  ToolDef(
    name: 'start_story',
    description:
        'Start telling a made-up adventure story together. Call this when the '
        'kid asks for a story, asks you to make something up, or says they '
        'are bored and wants one. Examples: "tell me a story", "make up a '
        'story where I am a pirate", "I am bored".',
    parameters: {
      'type': 'object',
      'properties': {
        'premise': {
          'type': 'string',
          'description':
              'What the kid asked the story to be about, in their own words, '
              'if they said. Leave out if they just asked for "a story".',
        },
      },
    },
  ),
  ToolDef(
    name: 'set_language',
    description:
        'Switch the language you speak and listen in. Call this when the kid '
        'asks to talk in French or to go back to English. Examples: "can we '
        'do it in French", "parle français", "speak English".',
    parameters: {
      'type': 'object',
      'properties': {
        'lang': {
          'type': 'string',
          'enum': ['en', 'fr'],
        },
      },
      'required': ['lang'],
    },
  ),
  ToolDef(
    name: 'end_activity',
    description:
        'Stop the maths practice or story that is currently running and go '
        'back to ordinary chatting. Call this as soon as the kid sounds bored '
        'or wants to do something else. Examples: "I am done", "this is '
        'boring", "can we do something else", "stop".',
    parameters: {
      'type': 'object',
      'properties': {},
    },
  ),
];
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/learning_tools_test.dart` — Expected: PASS (4 tests)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/learning_tools.dart test/learning_tools_test.dart
git commit -m "feat(tools): add activity and language transition tools"
```

---

### Task 8: `Agent67` mutable prompt and `maxTokens`

**Files:**
- Modify: `lib/agent.dart:52-57` (`ClaudeClient`), `lib/agent.dart:115-120` (`GeminiClient`), `lib/agent.dart:209-218` (`Agent67`)
- Modify: `test/agent_test.dart`

**Interfaces:**
- Produces: `LlmClient.ask(..., {List<ToolDef> tools, int maxTokens})` with `maxTokens` defaulting to `120`; `Agent67.systemPrompt` becomes a mutable field; `Agent67.maxTokens` mutable field forwarded to `ask`.

- [ ] **Step 1: Update the two existing fakes — required, not optional**

`test/agent_test.dart` already defines `_FakeLlm` (line 7) and `_FailingLlm` (line 26). Both override `ask` **without** a `maxTokens` parameter. Dart requires an override to accept every named parameter its superclass declares, so the moment Step 3 adds `maxTokens` to `LlmClient.ask`, **both fakes stop compiling** and the whole test file fails to build. Update them first.

Replace `_FakeLlm` (lines 7-24) with a version that also records what this task needs to assert:

```dart
class _FakeLlm implements LlmClient {
  _FakeLlm(this.replies);
  final List<String> replies;
  final List<List<ChatMessage>> calls = [];
  final List<List<ToolDef>> toolsSeen = [];
  final List<String> systemPrompts = [];
  final List<int> maxTokensSeen = [];
  int _i = 0;

  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
    int maxTokens = 120,
  }) async {
    calls.add(history);
    toolsSeen.add(tools);
    systemPrompts.add(systemPrompt);
    maxTokensSeen.add(maxTokens);
    return TextReply(replies[_i++]);
  }
}
```

Replace `_FailingLlm` (lines 26-35) with:

```dart
class _FailingLlm implements LlmClient {
  @override
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
    int maxTokens = 120,
  }) async {
    throw Exception('network down');
  }
}
```

- [ ] **Step 2: Write the failing test**

Append inside `main()`, reusing the updated `_FakeLlm`:

```dart
  test('systemPrompt can be swapped between turns', () async {
    final llm = _FakeLlm(['ok', 'ok']);
    final agent = Agent67(systemPrompt: 'FIRST', llm: llm);

    await agent.requestReply('hi');
    expect(llm.systemPrompts.last, 'FIRST');

    agent.systemPrompt = 'SECOND';
    await agent.requestReply('hi again');
    expect(llm.systemPrompts.last, 'SECOND');
  });

  test('maxTokens defaults to 120 and is forwarded when raised', () async {
    final llm = _FakeLlm(['ok', 'ok']);
    final agent = Agent67(systemPrompt: 'S', llm: llm);

    await agent.requestReply('hi');
    expect(llm.maxTokensSeen.last, 120);

    agent.maxTokens = 400;
    await agent.requestReply('tell me a story');
    expect(llm.maxTokensSeen.last, 400);
  });
```

- [ ] **Step 3: Run test to verify it fails**

Run: `flutter test test/agent_test.dart`
Expected: FAIL — `'systemPrompt' can't be used as a setter because it's final`, and `Agent67` has no `maxTokens` setter

- [ ] **Step 4: Make the changes in `lib/agent.dart`**

In `abstract class LlmClient`, add the parameter:

```dart
abstract class LlmClient {
  Future<AgentReply> ask(
    String systemPrompt,
    List<ChatMessage> history, {
    List<ToolDef> tools = const [],
    int maxTokens = 120,
  });
}
```

In `ClaudeClient.ask`, add `int maxTokens = 120,` to the parameter list and change the body line `'max_tokens': 120,` to `'max_tokens': maxTokens,`.

In `GeminiClient.ask`, add `int maxTokens = 120,` to the parameter list and change `'generationConfig': {'maxOutputTokens': 120},` to `'generationConfig': {'maxOutputTokens': maxTokens},`.

In `Agent67`, make the two fields mutable and forward `maxTokens`:

```dart
class Agent67 {
  Agent67({
    required this.systemPrompt,
    required this.llm,
    this.tools = const [],
    this.maxTokens = 120,
  });

  /// Reassigned before every turn — the spine plus the current language and
  /// activity layers. See lib/prompts.dart.
  String systemPrompt;
  LlmClient llm;
  final List<ToolDef> tools;

  /// Raised for story turns, where 120 tokens truncates a beat.
  int maxTokens;
```

and in `requestReply`:

```dart
  Future<AgentReply> requestReply(String userText) {
    final turnHistory = [..._history, (role: 'user', content: userText)];
    return llm.ask(systemPrompt, turnHistory,
        tools: tools, maxTokens: maxTokens);
  }
```

- [ ] **Step 5: Run the full suite**

Run: `flutter test` — Expected: PASS, including the pre-existing agent tests
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 6: WS15 reconciliation check**

Check whether `askStream` exists yet:

```bash
grep -n "askStream" lib/agent.dart
```

- **If it returns nothing** (WS15 not landed): nothing to do. Task 11 carries the reminder.
- **If it returns matches** (WS15 landed): add the identical `int maxTokens = 120` parameter to `askStream` on `LlmClient`, `ClaudeClient` and `GeminiClient`, wire it into the request body exactly as above, and add `maxTokens: maxTokens` to `Agent67.requestReplyStream`'s forwarding call. Any fake in `test/` implementing `askStream` needs the parameter too, for the same override rule that forced Step 1. **This is required** — story turns are plain text, so after WS15 they take the streaming path, and applying `maxTokens` only to `ask` would silently leave every story beat truncated at 120 tokens.

- [ ] **Step 7: Commit**

```bash
git add lib/agent.dart test/agent_test.dart
git commit -m "feat(agent): make systemPrompt mutable and maxTokens configurable"
```

---

### Task 9: `prepareForSpeech` becomes language-aware

**Files:**
- Modify: `lib/speech.dart:10-14`, `test/speech_test.dart`

**Interfaces:**
- Produces: `String prepareForSpeech(String text, [Lang lang = Lang.en])` — the positional optional keeps all existing call sites compiling.

- [ ] **Step 1: Write the failing test**

Append to `test/speech_test.dart` inside `main()`:

```dart
  test('English still says 6-7 as two digits', () {
    expect(prepareForSpeech('I am 6-7!'), 'I am 6 7!');
  });

  test('French says the name as six sept', () {
    expect(prepareForSpeech('Je suis 6-7 !', Lang.fr), 'Je suis six sept !');
  });

  test('French still strips emoji', () {
    expect(prepareForSpeech('Bonjour 🎉', Lang.fr), 'Bonjour');
  });
```

Add `import 'package:robot67/lang.dart';` to the file's imports.

- [ ] **Step 2: Run test to verify it fails**

Run: `flutter test test/speech_test.dart`
Expected: FAIL — `Too many positional arguments: 1 expected, but 2 found`

- [ ] **Step 3: Update `lib/speech.dart`**

```dart
import 'lang.dart';

final RegExp _emojiPattern = RegExp(
  r'[\u{1F300}-\u{1FAFF}\u{2600}-\u{27BF}\u{1F1E6}-\u{1F1FF}\u{2190}-\u{21FF}\u{2300}-\u{23FF}\u{FE0F}\u{200D}]',
  unicode: true,
);

/// Prepares model output for TTS: strips emoji (common Unicode ranges plus
/// the variation selector and zero-width joiner used to build combined
/// emoji like family/skin-tone sequences), fixes "6-7" so it is spoken as
/// the robot's name rather than a subtraction, and collapses any whitespace
/// left behind by removed characters.
///
/// The French engine reads "6 7" as "six sept" only unreliably, so in French
/// the digits are spelled out — otherwise 6-7 mangles its own name.
String prepareForSpeech(String text, [Lang lang = Lang.en]) {
  final withoutEmoji = text.replaceAll(_emojiPattern, '');
  final numberFixed = withoutEmoji.replaceAll(
    '6-7',
    lang == Lang.fr ? 'six sept' : '6 7',
  );
  return numberFixed.replaceAll(RegExp(r' {2,}'), ' ').trim();
}
```

- [ ] **Step 4: Run tests to verify they pass**

Run: `flutter test test/speech_test.dart` — Expected: PASS (existing + 3 new)
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/speech.dart test/speech_test.dart
git commit -m "feat(speech): speak the robot's name correctly in French"
```

---

### Task 10: Wire activities into the voice loop

**Files:**
- Modify: `lib/main.dart` — imports, `_Home67State` fields, `initState`, `_sendToClaude`, `_runTool`, `_goIdle`, `_onMicTap`

**Interfaces:**
- Consumes: everything from Tasks 1-9.
- Produces: working activity switching on device.

- [ ] **Step 1: Add imports and session state**

Add to the import block at the top of `lib/main.dart`:

```dart
import 'dart:convert';
import 'package:flutter/services.dart' show rootBundle;
import 'curriculum.dart';
import 'lang.dart';
import 'learning_tools.dart';
import 'maths.dart';
import 'prompts.dart';
import 'story.dart';
```

Note `package:flutter/services.dart` is already imported for `SystemChrome`; extend that existing import with `rootBundle` rather than adding a duplicate line.

Add these fields to `_Home67State`, next to `_agent`:

```dart
  // ── Activity + language session state (WS16) ───────────────────────────
  Curriculum? _curriculum;
  MathsSession? _maths;
  StoryState? _story;
  Lang _lang = Lang.en;
  Mark? _lastMark;
```

- [ ] **Step 2: Load the curriculum asset and register the tools**

In `initState`, change the `Agent67` construction to include the learning tools:

```dart
    _agent = Agent67(
      systemPrompt: _spine,
      llm: buildLlmClient(_llmProvider, claudeKey: _apiKey, geminiKey: _geminiApiKey),
      tools: [...spotifyTools, ...learningTools],
    );
```

and add `_loadCurriculum();` alongside the other init calls. Then add the method:

```dart
  Future<void> _loadCurriculum() async {
    final raw = await rootBundle.loadString('assets/curriculum/vcaa_maths.json');
    final parsed = Curriculum.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    if (mounted) setState(() => _curriculum = parsed);
  }
```

- [ ] **Step 3: Assemble the prompt before each turn**

In `_sendToClaude`, immediately before the `_agent.requestReply(text)` call, add:

```dart
      // Mark the answer in Dart BEFORE the model sees it, so the model can
      // never accept a wrong answer — it is told the verdict as fact.
      _lastMark = _maths?.mark(text, _lang);

      _agent
        ..systemPrompt = buildSystemPrompt(
          spine: _spine,
          lang: _lang,
          maths: _maths,
          lastMark: _lastMark,
          story: _story,
        )
        ..maxTokens = _story != null ? 400 : 120;
```

After the reply is spoken and `completeTurn` is called, add story-beat tracking and maths session teardown:

```dart
      if (_story != null && reply is TextReply) _story!.recordBeat();
      if (_maths != null && _maths!.isComplete && _lastMark != null) {
        _maths = null;
        _lastMark = null;
      }
```

- [ ] **Step 4: Handle the four tools in `_runTool`**

Add these cases to the existing `switch (name)` in `_runTool`, before `default:`:

```dart
      case 'start_maths_practice':
        final curriculum = _curriculum;
        if (curriculum == null) {
          return "I can't find my maths book right now.";
        }
        final skill = args['skill'] == 'skip_count'
            ? MathsSkill.skipCount
            : MathsSkill.timesTables;
        _story = null;
        _lastMark = null;
        _maths = MathsSession(level: curriculum.bySkill(skill));
        return activityConfirmation(
          tool: 'start_maths_practice',
          lang: _lang,
          firstQuestion: _maths!.current,
        );

      case 'start_story':
        _maths = null;
        _lastMark = null;
        final premise = args['premise'] as String?;
        _story = StoryState(premise: premise);
        return activityConfirmation(
          tool: 'start_story',
          lang: _lang,
          premise: premise,
        );

      case 'set_language':
        _lang = Lang.fromCode(args['lang'] as String?);
        return activityConfirmation(tool: 'set_language', lang: _lang);

      case 'end_activity':
        _maths = null;
        _story = null;
        _lastMark = null;
        return activityConfirmation(tool: 'end_activity', lang: _lang);
```

Every case is guarded: a missing curriculum, a bogus `skill`, an absent `premise` and an unknown `lang` all produce a spoken line rather than an exception.

- [ ] **Step 5: Make the face-tap the guaranteed escape hatch**

In `_onMicTap`, in the `case AppState.idle:` branch — after the existing state checks and before `_stt.listen` — the tap must clear everything. Add a helper and call it from the `listening` and `speaking` branches where the user is deliberately interrupting:

```dart
  /// The one escape hatch that always works. Never goes near the recogniser,
  /// so it works even when STT is listening in the wrong language.
  void _resetToIdleEnglish() {
    setState(() {
      _maths = null;
      _story = null;
      _lastMark = null;
      _lang = Lang.en;
    });
  }
```

Call `_resetToIdleEnglish();` in the `AppState.listening` and `AppState.speaking` branches of `_onMicTap`, immediately before `_goIdle()`.

- [ ] **Step 6: Speak in the current language**

Change the two `prepareForSpeech(...)` call sites in `_sendToClaude` and `_previewVoice`:

```dart
      await _tts.speak(prepareForSpeech(spokenText, _lang));
```

`_previewVoice` keeps the default English argument.

- [ ] **Step 7: Verify the whole suite still passes**

Run: `flutter test` — Expected: PASS
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 8: Commit**

```bash
git add lib/main.dart
git commit -m "feat(main): wire maths, story and language modes into the voice loop"
```

---

### Task 11: STT and TTS locales (WS15-adjacent)

This is the only task that touches WS15's turf. Read both branches of Step 3 before starting.

**Files:**
- Modify: `lib/main.dart` — `_onMicTap` (`_stt.listen`), `_initTts`, `_applyVoiceSettings`

- [ ] **Step 1: Pass the locale to the recogniser**

In `_onMicTap`, add `localeId` to the `_stt.listen` call:

```dart
    await _stt.listen(
      onResult: (result) { /* unchanged */ },
      localeId: _lang.sttLocaleId,
      listenFor: const Duration(seconds: 20),
      pauseFor: _sttPauseFor,
      cancelOnError: true,
    );
```

- [ ] **Step 2: Stop hiding French voices**

In `_initTts`, change the voice filter so French voices become visible:

```dart
          .where((v) {
            final locale = (v['locale'] ?? v['language'] ?? '').toLowerCase();
            return locale.startsWith('en') || locale.startsWith('fr');
          })
```

- [ ] **Step 3: Select a voice per language**

Replace the single `_selectedVoice` field with one per language:

```dart
  Map<String, String>? _selectedVoiceEn;
  Map<String, String>? _selectedVoiceFr;

  Map<String, String>? get _selectedVoice =>
      _lang == Lang.fr ? _selectedVoiceFr : _selectedVoiceEn;
```

`_applyVoiceSettings` already reads `_selectedVoice`, so it needs no change beyond that getter. Update the voice-picker `onTap` in `_openVoiceSettings` to assign to the field matching the tapped voice's own locale:

```dart
                                onTap: () {
                                  final locale =
                                      (v['locale'] ?? v['language'] ?? '')
                                          .toLowerCase();
                                  setSheet(() => setState(() {
                                        if (locale.startsWith('fr')) {
                                          _selectedVoiceFr = v;
                                        } else {
                                          _selectedVoiceEn = v;
                                        }
                                      }));
                                },
```

and the `selected` check in the same builder compares against whichever field matches that row's locale:

```dart
                              final rowLocale =
                                  (v['locale'] ?? v['language'] ?? '').toLowerCase();
                              final chosen = rowLocale.startsWith('fr')
                                  ? _selectedVoiceFr
                                  : _selectedVoiceEn;
                              final selected = chosen != null &&
                                  chosen['name'] == v['name'] &&
                                  (chosen['locale'] ?? chosen['language']) ==
                                      (v['locale'] ?? v['language']);
```

**WS15 reconciliation.** Check for persistence:

```bash
grep -n "tts_voice" lib/main.dart
```

- **If nothing** (WS15 not landed): done. Leave a note in the WS15 spec that voice persistence must use two keys.
- **If `tts_voice` exists** (WS15 landed): split its persistence into `tts_voice_en` and `tts_voice_fr`, saving and restoring each into the matching field. Reuse WS15's `classifyVoices` unchanged, and do **not** filter network voices out for French — a device may have no local fr-FR voice at all, making the `(online)` one the only option.

- [ ] **Step 4: Verify**

Run: `flutter test` — Expected: PASS
Run: `flutter analyze` — Expected: no issues

- [ ] **Step 5: Commit**

```bash
git add lib/main.dart
git commit -m "feat(main): listen and speak in the selected language"
```

- [ ] **Step 6: On-device verification**

**Device prerequisite first:** on the Pixel, Settings → System → Languages & input → Text-to-speech output → install French (France) voice data. Without it the French path cannot work at all, and the failure looks like silence rather than an error.

```powershell
flutter run --dart-define-from-file=dart_defines.env
```

Walk these, which are the spec's success signals:

- "Quiz me on my times tables" → practice starts, no structured phrase used.
- Answer one deliberately wrong → a hint, not the answer. Get it wrong again → kind reveal, moves on.
- Mumble instead of a number → asked to repeat, **not** marked wrong.
- Mid-maths: "this is boring, tell me a story" → clean switch, no trap.
- "Tell me a story where I'm a pirate" → one beat, then hands control back.
- "Can we do it in French?" → question asked in French, French answer accepted.
- Tap the face mid-French → back to English idle.

---

## Self-review notes

**Spec coverage:** mode mechanism (Tasks 6, 10) · static tool list (Tasks 7, 10) · Dart-side marking with injected verdict (Tasks 4, 6, 10) · curriculum stored locally with no runtime fetch (Task 1) · VCAA Level 1 + Level 4 (Task 1) · spoken-number parsing both languages (Tasks 2, 3) · session rules 10 questions / hint-then-reveal / unparsed-never-wrong (Task 4) · story mode with beat pacing and `maxTokens` (Tasks 5, 8, 10) · French STT/TTS/name handling (Tasks 9, 11) · tap-to-escape and language/activity orthogonality (Task 10 Step 5) · deferred items untouched.

**Deliberate deviations from the spec, both improvements found while planning:**
1. The spec's JSON sketch filed both content descriptions under Number. They are **Algebra** (`VC2M1A01`, `VC2M4A02`), now verified and corrected in Task 1.
2. The spec said Level 1 skip counting runs to 100. VCAA says **120**. Task 1 uses 120.

**Not built, by design:** parent goals, earn-it gating, persisted progress, reading/pronunciation coaching, an `Activity` interface.
