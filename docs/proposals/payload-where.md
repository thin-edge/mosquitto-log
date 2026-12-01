# Proposal: typed payload filters for `mqtt-log` (`--where`)

Status: **Approved** (revised after review: `has`/`nothas`, `[all]` vacuous truth, `is` kept)
Date: 2026-12-01

## 1. Problem

`--payload-contains` and `--payload-matches` test the raw payload text. For
JSON payloads that is fragile: `--payload-matches '"temp":3[1-9]'` breaks on
whitespace, key order, `31.0`, nested objects and arrays, and cannot express
"temperature above 30" at all.

Every file record already carries the payload as a parsed JSON tree
(`payload_json`), and `mqtt-log` already parses each record with `std.json`. A
small, typed assertion language over that tree covers the common checks
without reinventing jq.

## 2. Decisions already made

- Pure Zig, no libjq or PCRE2 (build effort across all cross-compile targets,
  binary size on edge devices).
- Paths are relative to `payload_json`. When `payload_json` is absent (JSON
  scalars like `22.5`, or text), `payload` is parsed as JSON instead. If that
  fails (plain text, binary), the payload has no JSON root.
- A missing field makes a condition false, including `!=`, `!~` and `nothas`.
  The exception is the leading `!` negation (section 4.4); `has`/`nothas` let
  users check presence strictly (section 4.5).
- The right-hand side is compared **typed** when it parses as a JSON literal,
  otherwise it is treated as a string.
- `--where` is repeatable; all conditions are ANDed, and ANDed with every other
  filter.
- `~` uses the built-in regex engine (`cli/src/regex.zig`).

## 3. Syntax

```
condition  := [ "!" ] path op value
path       := "." | [ "." ] step { step }
step       := key | "." key | "[" index "]" | "[" json-string "]"
            | "[*]" | "[all]" | ".#"
key        := 1+ characters other than  . [ ] = ! < > ~ and whitespace
index      := integer, negative counts from the end (-1 = last element)
op         := "=" | "==" | "!=" | ">" | ">=" | "<" | "<=" | "~" | "!~"
            | "is" | "has" | "nothas"
value      := JSON literal | bare string            (for = != > >= < <=)
            | regex pattern                         (for ~ !~)
            | string|number|bool|null|array|object  (for is)
            | key | json-string | index             (for has nothas)
```

- Whitespace around a symbol operator is optional and ignored: `temp>30` and
  `temp > 30` are the same. The word operators `is`, `has` and `nothas` need
  whitespace on both sides. To compare against a string with leading or
  trailing spaces, quote it as a JSON string: `name = " ON "`.
- An operator is always required; presence is checked with `has`/`nothas`.
- `.` alone is the payload root. A leading `.` is optional: `.temp` = `temp`.
- `a.b` is always an object key; `a[0]` is always an array index. `a.0` is the
  key `"0"`, not an index.
- Keys that contain `.`, `[`, `]`, spaces or operator characters are quoted with
  JSON string syntax in brackets: `["key.with.dots"]`, `meta["a b"]`.
- Always wrap the expression in **single quotes** in the shell: `>` and `<`
  are redirects, and `!` triggers history expansion in interactive bash.
- `--where=a=1` works: the flag parser splits at the first `=`, so the value is
  `a=1`.

## 4. Semantics

### 4.1 Typed comparison

| Left value | Right literal | `=` | Ordering `> >= < <=` |
|------------|---------------|-----|----------------------|
| number | number | numeric (`20 = 20.0`) | numeric |
| string | string (quoted or bare) | byte-exact | byte-wise lexicographic |
| bool / null | `true` / `false` / `null` | exact | parse error |
| array / object | JSON array / object | deep equality, object key order ignored | parse error |
| any other combination | | false (`!=` true) | false |

So `"20"` and `20` never compare equal: `code = 20` does not match
`{"code":"20"}`, and `code = "20"` does not match `{"code":20}`. A bare value
that is not valid JSON is a string: `state = ON` is `state = "ON"`, and
`id = 007` is `id = "007"` (leading zeros are not valid JSON numbers).

Ordering with a `true`/`false`/`null`/array/object literal is rejected when the
flag is parsed (exit 2), so typos fail loudly instead of matching nothing.

String ordering is plain byte order. It is correct for ISO 8601 timestamps
written in the same format and time zone (`2026-12-01T10:00:00Z`), not across
mixed offsets or precisions.

### 4.2 Regex (`~`, `!~`)

The right-hand side is taken verbatim as a pattern (never JSON-parsed) and
compiled when the flag is parsed (exit 2 on an invalid pattern). It only tests
**string** values; numbers, booleans and containers never match `~` or `!~`.
Matching is unanchored, like `--payload-matches`.

### 4.3 Arrays: `[*]`, `[all]`, `.#`

- `[*]` means **any**: the condition holds if it holds for at least one
  element. `tags[*] = "alarm"` is "tags contains alarm".
- `[all]` means **every**: the condition holds for every element. An element
  where the rest of the path is missing fails. An empty array matches
  (vacuous truth, as in jq's `all`); add `--where 'sensors.# > 0'` to require
  at least one element.
- Several wildcards nest: `zones[*].sensors[all].ok = true` is "some zone where
  every sensor is ok".
- `.#` is the number of elements of an array, or keys of an object. It must be
  the last step. The syntax follows GJSON (`friends.#`), the path language used
  by many Go tools. It avoids `length` (which would shadow a real key named
  `length`), avoids a function call syntax, and a leading `#` (`#values`) would
  be a shell comment when unquoted.

A `[*]`/`[all]` step on a non-array, or an index out of range, is "missing".

### 4.4 Negation `!`

A leading `!` negates the whole condition, after quantifiers are applied:

- `!. has error` is "does not have `error`", including when the payload is
  not JSON at all.
- `!tags[*] = "alarm"` is "no element of tags equals alarm" (**none**).
- `!sensors[*].temp > 30` is "no sensor is above 30".

Because `!` is a plain negation, it is **true when the field is missing**
(`!tags[*] = "alarm"` matches `{}`). This is the one exception to "missing
means false". To require the field as well, add `has`:
`--where '. has tags' --where '!tags[*] = "alarm"'`.

This differs from `!=`, which keeps "missing means false": `status != "ok"`
does not match `{}`, while `!status = "ok"` does.

### 4.5 Presence: `has`, `nothas`

Following jq's `has(key)`, the left side is the **container** and the right
side is the key (bare or JSON-quoted) or, for arrays, an index:

- `. has error` / `device has id` / `meta has "a.b"`: the object has that key
  (its value may be `null`).
- `values has 0` / `values has -1`: the index is in range (non-empty array).
- `. nothas error`: the container **exists and is an object/array** without
  that key/index. It is false when the container is missing or the payload is
  not JSON, so it is the strict form of `!. has error`.
- Quantifiers work as usual: `sensors[*] has temp` (some sensor has temp),
  `sensors[all] has temp`, `sensors[*] nothas temp` (some sensor lacks temp).

| Payload | `. has error` | `. nothas error` | `!. has error` |
|---------|---------------|------------------|----------------|
| `{"error":"timeout"}` | yes | no | no |
| `{"status":"ok"}` | no | yes | yes |
| `ON` (text) | no | no | yes |

### 4.6 Type checks (`is`)

`path is <type>` where type is `string`, `number`, `bool`, `null`, `array` or
`object`. It is cheap to implement and useful for schema-style assertions in
tests, e.g. "no message has a non-numeric temp": `--where '. has temp'
--where '!temp is number' --max-count 0`. There is no `integer` type: JSON does not
distinguish `22` from `22.0`.

### 4.7 Non-JSON payloads

| Payload | Root used for `--where` |
|---------|-------------------------|
| JSON object / array | `payload_json` |
| JSON scalar (`22.5`, `"ON"`, `true`) | `payload` parsed as JSON |
| Text that is not JSON (`ON`, `70,tenant,...`) | none: every condition false, every `!` condition true |
| Binary (only `payload_base64`) | none |
| Events without a payload (connect, subscribe, ...) | none |

To select by payload kind use the existing `-e json|text|binary`. Text and
binary payloads keep using `--payload-contains` and
`--payload-matches`.

### 4.8 Paths in `--fields` and `--format`

The same path syntax is accepted after a record field name in `--fields`,
`--format` and the `table`/`json`/`ndjson` projections. A field name that
contains `.` or `[` is a path: the first key is the record field, the rest is
resolved inside it. Paths under `payload_json` use the same root as `--where`
(including the fallback to parsing `payload`). A bare `--fields payload_json`
is unchanged: it is the record field as written, absent for scalar payloads.

```
mqtt-log --fields timestamp,topic,payload_json.temp -o table
mqtt-log --format '{timestamp} {payload_json.device.status.code}'
mqtt-log --fields 'topic,payload_json.sensors[*].temp' -o ndjson
  -> {"topic":"t","payload_json.sensors[*].temp":[31,25]}
```

- The output key / column header is the path string as typed.
- A missing path is omitted (`text`, `list`, `json`) or empty (`table`,
  `--format`), like a missing record field today.
- `[*]` and `[all]` in a projection both yield a JSON array of the values found.
- `.#` yields the count.
- `--fields` splits on commas, so a quoted key containing `,` cannot be used in
  `--fields` (it works in `--where` and `--format`).

## 5. Examples

All examples assume `--where '<expression>'` (single-quoted). "Yes" / "no" is
whether the record is kept.

### 5.1 Object access

| `--where` | Payload | Match |
|-----------|---------|-------|
| `device.status.code = 200` | `{"device":{"status":{"code":200}}}` | yes |
| `device.status.code = 200` | `{"device":{"status":{"code":500}}}` | no |
| `device.status.code = 200` | `{"device":{}}` | no (missing) |
| `device.status.code = 200` | `{"device":"offline"}` | no (not an object) |
| `.temp > 20` | `{"temp":22.5}` | yes (leading `.` optional) |

### 5.2 Array index

| `--where` | Payload | Match |
|-----------|---------|-------|
| `values[0] > 10` | `{"values":[12,3,0]}` | yes |
| `values[0] > 10` | `{"values":[5,30]}` | no |
| `values[-1] = 0` | `{"values":[12,3,0]}` | yes (last element) |
| `values[-2] = 3` | `{"values":[12,3,0]}` | yes |
| `values[5] = 0` | `{"values":[12,3,0]}` | no (out of range) |
| `values has 0` | `{"values":[]}` | no (non-empty check) |
| `values has -1` | `{"values":[7]}` | yes |
| `[0].id = "a"` | `[{"id":"a"},{"id":"b"}]` | yes (root array) |
| `values.0 = 12` | `{"values":[12]}` | no (`.0` is a key, not an index) |

### 5.3 Quoted keys

| `--where` | Payload | Match |
|-----------|---------|-------|
| `["key.with.dots"] = 1` | `{"key.with.dots":1}` | yes |
| `key.with.dots = 1` | `{"key.with.dots":1}` | no (means `key` → `with` → `dots`) |
| `meta["a b"] = true` | `{"meta":{"a b":true}}` | yes |
| `["x=y"] = 1` | `{"x=y":1}` | yes |
| `c8y_Temperature.T.value > 30` | `{"c8y_Temperature":{"T":{"value":31}}}` | yes (bare keys allow `_` and `-`) |

### 5.4 Has / does not have (`has`, `nothas`, `!`)

| `--where` | Payload | Match |
|-----------|---------|-------|
| `. has error` | `{"error":"timeout"}` | yes |
| `. has error` | `{"error":null}` | yes (present, value null) |
| `. has error` | `{"status":"ok"}` | no |
| `. nothas error` | `{"status":"ok"}` | yes |
| `. nothas error` | `{"error":"timeout"}` | no |
| `. nothas error` | `ON` (text) | no (strict: no JSON root) |
| `!. has error` | `{"status":"ok"}` | yes |
| `!. has error` | `ON` (text) | yes (lenient: negation of false) |
| `device has id` | `{"device":{"id":"d1"}}` | yes |
| `device nothas id` | `{}` | no (`device` missing) |
| `device nothas id` | `{"device":"offline"}` | no (not an object) |
| `has error` | | rejected at parse time (container path missing; use `. has error`) |
| `meta has "a.b"` | `{"meta":{"a.b":1}}` | yes (quoted key) |
| `sensors[*] has temp` | `{"sensors":[{"id":1},{"temp":3}]}` | yes |
| `sensors[all] has temp` | `{"sensors":[{"id":1},{"temp":3}]}` | no |
| `sensors[*] nothas temp` | `{"sensors":[{"id":1},{"temp":3}]}` | yes |

### 5.5 Equality and inequality

| `--where` | Payload | Match |
|-----------|---------|-------|
| `state = "ON"` | `{"state":"ON"}` | yes |
| `state = ON` | `{"state":"ON"}` | yes (bare value is a string) |
| `state = on` | `{"state":"ON"}` | no (case-sensitive) |
| `count = 20` | `{"count":20}` | yes |
| `count = 20` | `{"count":20.0}` | yes (numeric) |
| `count = 20` | `{"count":"20"}` | no (string vs number) |
| `count = "20"` | `{"count":"20"}` | yes |
| `count = "20"` | `{"count":20}` | no |
| `id = 007` | `{"id":"007"}` | yes (`007` is not JSON, so a string) |
| `enabled = true` | `{"enabled":true}` | yes |
| `enabled = true` | `{"enabled":"true"}` | no |
| `enabled = "true"` | `{"enabled":"true"}` | yes |
| `reading = null` | `{"reading":null}` | yes |
| `reading = null` | `{}` | no (missing is not null) |
| `state != "ON"` | `{"state":"OFF"}` | yes |
| `state != "ON"` | `{"state":"ON"}` | no |
| `state != "ON"` | `{}` | no (missing) |
| `count != 20` | `{"count":"20"}` | yes (different types are not equal) |
| `count == 20` | `{"count":20}` | yes (`==` is an alias) |
| `tags = []` | `{"tags":[]}` | yes (deep equality) |
| `pos = [1,2]` | `{"pos":[1,2]}` | yes |
| `pos = {"y":2,"x":1}` | `{"pos":{"x":1,"y":2}}` | yes (key order ignored) |
| `name = " ON "` | `{"name":" ON "}` | yes (quote to keep spaces) |

### 5.6 Ordering

| `--where` | Payload | Match |
|-----------|---------|-------|
| `temp > 30` | `{"temp":30.5}` | yes |
| `temp > 30` | `{"temp":30}` | no |
| `temp >= 30` | `{"temp":30}` | yes |
| `temp < 0` | `{"temp":-4}` | yes |
| `temp <= -4` | `{"temp":-4}` | yes |
| `temp > 30` | `{"temp":"35"}` | no (string vs number) |
| `time >= "2026-12-01T00:00:00Z"` | `{"time":"2026-12-01T08:00:00Z"}` | yes |
| `time < "2026-12-01T00:00:00Z"` | `{"time":"2026-11-30T23:59:59Z"}` | yes |
| `version >= "2.0"` | `{"version":"10.0"}` | no (byte order: `"1" < "2"`) |
| `enabled > true` | | rejected at parse time (exit 2) |

### 5.7 Regex

| `--where` | Payload | Match |
|-----------|---------|-------|
| `name ~ ^tmp` | `{"name":"tmp-sensor"}` | yes |
| `name ~ ^tmp` | `{"name":"sensor-tmp"}` | no |
| `name ~ \bON\b` | `{"name":"LIGHT ON"}` | yes (needs the `\b` regex PR) |
| `name ~ \bON\b` | `{"name":"ONLINE"}` | no (needs the `\b` regex PR) |
| `name !~ ^tmp` | `{"name":"sensor"}` | yes |
| `name ~ ^tmp` | `{}` | no (missing) |
| `code ~ ^2` | `{"code":200}` | no (regex only tests strings) |
| `name ~ ([` | | rejected at parse time (exit 2) |

### 5.8 Array contains / does not contain

| `--where` | Payload | Match |
|-----------|---------|-------|
| `tags[*] = "alarm"` | `{"tags":["info","alarm"]}` | yes |
| `tags[*] = "alarm"` | `{"tags":["info"]}` | no |
| `tags[*] = "alarm"` | `{"tags":[]}` | no |
| `values[*] = 0` | `{"values":[3,0,1]}` | yes |
| `!tags[*] = "alarm"` | `{"tags":["info"]}` | yes (none) |
| `!tags[*] = "alarm"` | `{"tags":["info","alarm"]}` | no |
| `!tags[*] = "alarm"` | `{"tags":[]}` | yes |
| `!tags[*] = "alarm"` | `{}` | yes (missing; add `--where '. has tags'` to exclude) |

### 5.9 Any / none / all on a nested field

Payload A: `{"sensors":[{"id":"s1","temp":31},{"id":"s2","temp":25}]}`
Payload B: `{"sensors":[{"id":"s1","temp":20},{"id":"s2","temp":25}]}`
Payload C: `{"sensors":[{"id":"s1","temp":35},{"id":"s2"}]}`
Payload D: `{"sensors":[]}`

| `--where` | A | B | C | D |
|-----------|---|---|---|---|
| `sensors[*].temp > 30` (any) | yes | no | yes | no |
| `!sensors[*].temp > 30` (none) | no | yes | no | yes |
| `sensors[all].temp > 20` (all) | yes | no (20 is not > 20) | no (s2 has no temp) | yes (empty) |
| `sensors[all].temp >= 20` (all) | yes | yes | no | yes (empty) |
| `sensors[all] has temp` | yes | yes | no | yes (empty) |
| `sensors[*].id = "s2"` | yes | yes | yes | no |
| `!sensors[all].temp >= 20` (not all) | no | no | yes | no |

`sensors[all].temp >= 20` combined with `--where 'sensors.# > 0'` matches A
and B only.

Nested wildcards: `zones[*].sensors[all].ok = true` matches
`{"zones":[{"sensors":[{"ok":false}]},{"sensors":[{"ok":true},{"ok":true}]}]}`
(the second zone) and not `{"zones":[{"sensors":[{"ok":true},{"ok":false}]}]}`.

### 5.10 Length and empty / non-empty

| `--where` | Payload | Match |
|-----------|---------|-------|
| `values.# = 3` | `{"values":[1,2,3]}` | yes |
| `values.# > 3` | `{"values":[1,2,3]}` | no |
| `values.# = 0` | `{"values":[]}` | yes (empty) |
| `values.# > 0` | `{"values":[]}` | no (non-empty) |
| `values = []` | `{"values":[]}` | yes (empty, alternative form) |
| `values has 0` | `{"values":[1]}` | yes (non-empty, alternative form) |
| `meta.# = 2` | `{"meta":{"a":1,"b":2}}` | yes (object key count) |
| `name.# > 0` | `{"name":"abc"}` | no (strings have no `.#`) |
| `values.# = 0` | `{}` | no (missing) |
| `sensors[*].values.# = 0` | `{"sensors":[{"values":[1]},{"values":[]}]}` | yes |
| `.# = 2` | `[1,2]` | yes (root array) |

### 5.11 Type checks

| `--where` | Payload | Match |
|-----------|---------|-------|
| `temp is number` | `{"temp":22.5}` | yes |
| `temp is number` | `{"temp":"22.5"}` | no |
| `temp is string` | `{"temp":"22.5"}` | yes |
| `error is null` | `{"error":null}` | yes |
| `tags is array` | `{"tags":[]}` | yes |
| `meta is object` | `{"meta":{}}` | yes |
| `ok is bool` | `{"ok":false}` | yes |
| `!temp is number` | `{"temp":"hot"}` | yes |
| `!temp is number` | `{}` | yes (missing; add `--where '. has temp'` to exclude) |
| `. is number` | `22.5` | yes |
| `temp is integer` | | rejected at parse time (exit 2) |

### 5.12 JSON scalar and non-JSON payloads

| `--where` | Payload (`payload_encoding`) | Match |
|-----------|------------------------------|-------|
| `. > 20` | `22.5` (json scalar) | yes |
| `. = "ON"` | `"ON"` (json scalar) | yes |
| `. = ON` | `ON` (text) | no (text is not JSON) |
| `. = true` | `true` (json scalar) | yes |
| `. is object` | `{"a":1}` | yes |
| `. nothas a` | `ON` (text) | no (no JSON root) |
| `!. has a` | `<binary>` | yes |
| `temp > 0` | `<binary>` | no |
| `temp > 0` | `connect` event (no payload) | no |

### 5.13 Combining flags

| Command | Kept records |
|---------|--------------|
| `--where 'temp > 20' --where 'temp < 30'` | `{"temp":25}` yes; `{"temp":35}` no (all `--where` are ANDed) |
| `--where '. has tags' --where '!tags[*] = "alarm"'` | `{"tags":["info"]}` yes; `{}` no |
| `--topic 'te/+/+/+/+/m/+' --where 'temp > 30'` | only measurement topics with temp above 30 |
| `--type publish_in --where 'status = "failed"' --max-count 0 -q` | exit 1 and print the criteria if any inbound message reports `failed` |
| `--topic 'te/device/main///cmd/+/+' --where 'status = "successful"' --min-count 1 -q` | exit 0 when at least one command succeeded |
| `--where 'sensors[*].temp > 30' --payload-contains s1` | both must hold |

On a failed assertion, each condition is echoed with the other criteria:

```
mqtt-log: assertion failed: expected at most 0 matching message(s), but found 2
  criteria:
    dir: /var/log/mosquitto (recursive)
    type: publish_in
    where: status = "failed"
```

### 5.14 Paths in output

Payload: `{"temp":22.5,"device":{"status":{"code":200}},"sensors":[{"temp":31},{"temp":25}]}`

| Command | Output (per record) |
|---------|---------------------|
| `--fields topic,payload_json.temp` | `topic=t payload_json.temp=22.5` |
| `--fields topic,payload_json.temp -o table` | columns `topic`, `payload_json.temp` |
| `--fields 'payload_json.sensors[*].temp' -o ndjson` | `{"payload_json.sensors[*].temp":[31,25]}` |
| `--fields 'payload_json.sensors.#'` | `payload_json.sensors.#=2` |
| `--fields 'payload_json.sensors[-1].temp'` | `payload_json.sensors[-1].temp=25` |
| `--format '{topic} {payload_json.device.status.code}'` | `t 200` |
| `--fields payload_json.missing` | field omitted |
| `--fields 'payload_json[0]'` on payload `[7,8]` | `payload_json[0]=7` |

## 6. Deliberately not supported

| Feature | Why not |
|---------|---------|
| OR between conditions, parentheses | Flags are ANDed; a boolean expression language is where jq starts. Use regex alternation on one field (`state ~ ^(ON|OFF)$`), `tags[*]` for "one of", or run the command twice. |
| Functions (`length()`, `keys`, `tostring`, `ascii_downcase`) | Only length is common, and `.#` covers it. |
| Arithmetic, comparing two paths (`a > b`) | Needs an expression evaluator and type coercion rules. |
| Recursive descent (`..`), slices (`[1:3]`), filters inside paths (`[?(@.x>1)]`) | `[*]`/`[all]` cover the log-filtering cases; the rest is JSONPath. |
| Paths over record fields (`--where topic = ...`) | Existing flags (`--topic`, `--client`, `--qos`, ...) cover them; `--where` is about the payload. |
| Case-insensitive compare, string length, date parsing | Use `~` with a class (`[Oo][Nn]`), or same-format ISO strings. |
| Type coercion (`"20"` = `20`) | Silent coercion hides schema bugs; use `~ ^20$` on strings or `is` to check the type. |
| Regex on numbers | `~` is for strings; numbers have `= > <`. |
| Single-quoted strings in values or keys | The shell already uses single quotes around the whole expression. |

## 7. Implementation outline

- `cli/src/where.zig` (new): `Path` (parsed steps), `Condition` (negated, path,
  op, value or compiled regex, type), `parse(arena, text) !Condition` with a
  human-readable error, `resolveRoot(arena, record) ?Value` (payload_json,
  else parse `payload`), `eval(arena, cond, root) !bool`, and
  `project(arena, path, value) ?Value` for output.
- `options.zig`: `wheres: []const where.Condition` (each keeps its `raw` text for messages),
  `--where` parsing with errors such as
  `invalid --where 'temp >': missing value after '>'`, and help text.
- `filter.zig`: in `matches`, resolve the root once per record and evaluate
  each condition.
- `main.zig`: `describeCriteria` prints one `where: <expr>` line per condition.
- `output.zig`: field names containing `.` or `[` resolve through
  `where.project` in `text`, `list`, `table`, `json`/`ndjson` and `--format`.
- Tests: one unit test per example row in section 5. The `\b` examples run
  once the word-boundary regex PR is merged; until then they use
  `(^|\W)ON(\W|$)`.
- README: extend the payload matching section.

## 8. Review decisions

1. `!` stays a plain negation (true on a missing field). Presence is checked
   explicitly with jq-style `has` / `nothas`, so users choose between lenient
   (`!. has x`) and strict (`. nothas x`).
2. `[all]` on an empty array is true (vacuous truth); combine with `.# > 0`
   to require elements.
3. `is` type checks are kept.
