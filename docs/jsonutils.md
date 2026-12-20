# Persistent JSON with thetos/jsonutils

Import `thetos/jsonutils` for a persistent `JsonValue`. Its objects use
`TrieMap`, arrays use `FlexVec`, and strings and object keys use `ImmStr`.
Copying a value is O(1). Edits share unchanged subtrees with earlier
versions. Object member order is unspecified.

```nim
import thetos/jsonutils

let before = parseJsonValue("""{"items":[1,2]}""")
let after = before.put("items", before["items"].pushBack(toJson(3)))
assert before["items"].jsonTo(seq[int]) == @[1, 2]
assert after["items"].jsonTo(seq[int]) == @[1, 2, 3]
```

## Building and reading values

`parseJson` and `parseJsonValue` read a single document from a string with
Nim's JSON tokenizer. Trailing input, invalid tokens and nesting beyond the
parser's 1,000-level limit raise `JsonParsingError`. A later occurrence of an
object key replaces an earlier one. Use [Packed JSON](packed_json.md) when
duplicate keys, whitespace or exact number spelling must survive a round trip.

```nim
import std/options
import thetos/jsonutils

let config = %*{"ports": [8080, 8081], "owner": nil}
assert config.kind == JObject
assert config["ports"][0].getInt == 8080
assert config.get("owner").get.kind == JNull
assert config.get("absent").isNone
assert config["ports"].get(2).isNone
assert parseJson($config) == config
```

Use `%*` for nested literals and `%` or `toJson` for a typed value.
The default `JsonValue` is JSON null. Scalar constructors are `newJNull`,
`newJBool`, `newJInt`, `newJFloat` and `newJString`. Start an empty
container with `newJArray()` or `newJObject()`. To initialize from values,
pass an open array of nodes to `initJsonArray` or an open array of
`(string, JsonValue)` pairs to `initJsonObject`.

| Operation | Behavior |
|---|---|
| `kind`, `len` | Read the node kind and number of elements or members. Scalars have length zero. |
| `node[key]`, `node[index]` | Borrow a required member by string or ImmStr, or a zero-based array element. Missing keys raise `KeyError`. Invalid indices can raise a defect. |
| `hasKey(key)`, `get(key)`, `get(index)` | Safe lookups return false or `none` for absent entries or unrelated kinds. |
| `getBool`, `getInt`, `getFloat` | Read a bool, BiggestInt or float. Integers promote to floats. A wrong kind raises `ValueError`. |
| `getStr`, `getImmStr` | Copy string bytes or share immutable storage. `isRawNumber` distinguishes a number stored as text from a quoted string. |
| `items`, `pairs` | Iterate array elements in order or object members with ImmStr keys in unspecified order. |
| `==`, `hash` | Compare or hash by structure. Object insertion order is irrelevant. |
| `$node`, `node.pretty()` | Produce compact JSON or indented output. Native Nim's `pretty` takes an optional indentation width. |

## Editing a snapshot

Use `put(key, value)` to insert or replace a member and `put(index, value)`
to replace an existing array element. `pushBack(value)` appends an element.
`erase(key)` and `erase(index)` remove entries. Each returns a new value.
For a variable, `[]=` and `add` update the variable while preserving copies.

```nim
import thetos/jsonutils

var doc = %*{"rows": [{"id": 1}]}
let original = doc
doc.setPath(("rows", 0, "id"), toJson(2))
doc.setPath(("rows", 0, "active"), newJBool(true))
assert original["rows"][0]["id"].getInt == 1
assert doc["rows"][0]["active"].getBool
let empty = doc.put("rows", doc["rows"].erase(0))
assert empty["rows"].len == 0
assert doc["rows"].len == 1
```

`setPath` accepts a nonempty tuple of keys and indices. Intermediate
members must exist. Only the final object key can be new. A missing key
raises `KeyError`, a mismatched kind raises `ValueError`, and an index past
the end raises `IndexDefect`. Validate untrusted indices with `get` first.

## Typed conversion and hooks

`toJson(value, options)` builds a persistent tree. `node.jsonTo(T, options)`
returns a new value of type `T`. `fromJson(dest, node, options)` updates an
existing variable. Use the latter to retain omitted fields in a partial
update. Decoding can update earlier fields before a later error. Decode into
a temporary first if the destination must remain unchanged on failure.

```nim
import thetos/jsonutils

type Profile = object
  displayName: string
  age: int

var profile = Profile(displayName: "Ada", age: 30)
let patch = parseJson("""{"display_name":"A","revision":2}""")
profile.fromJson(patch, Joptions(
  fieldCase: jfcSnake, allowMissingKeys: true, allowExtraKeys: true))
assert profile.displayName == "A" and profile.age == 30
```

Typed conversions build and read the persistent tree directly. Define
`toJsonHook` and `fromJsonHook` in scope for your type. The conversion
engine prefers a hook that accepts options and also accepts a hook that
omits them. Options propagate to nested fields and collection elements.

```nim
import thetos/jsonutils

type UserId = distinct string

proc toJsonHook(id: UserId, opt: ToJsonOptions): JsonNode =
  newJString(string(id))

proc fromJsonHook(id: var UserId, node: JsonNode, opt: Joptions) =
  id = UserId(node.getStr)

let ids = parseJson("""["user-7"]""").jsonTo(seq[UserId])
assert toJson(ids) == %*["user-7"]
```

## Interoperability with std/jsonutils

Here `JsonNode` aliases `JsonValue`. The hook signatures, option names,
scalar constructors, `add`, and object assignment support common hook bodies
written for `std/[json, jsonutils]`. Switching imports recompiles those hooks
for the chosen node type. `getStr` returns a Nim string and `getImmStr` shares
the stored bytes. Use `put` to replace nested members while retaining snapshots.
Use `toJsonValue` and `toJsonNode` at boundaries with mutable stdlib trees.

Objects and named tuples encode as objects. Positional tuples, arrays, sequences
and sets encode as arrays. `Option.none` and nil references encode as null.
`Joptions` controls missing and extra object fields, and `ToJsonOptions.enumMode`
selects enum ordinals, symbols, or display strings. Node reference and copy modes
both share the persistent snapshot. Serializing node internals with
`joptJsonNodeAsObject` raises `ValueError`. On native Nim, nested case objects
decode using the active discriminators. With `allowMissingKeys`, existing
fields survive partial updates, including fields of sequence elements.
Sparse enums default to display strings, matching Nim 2.2 and 2.4.
Use `-d:nimPreviewJsonutilsHoleyEnum` to encode their ordinals instead.

On native Nim, `copy` shares a snapshot. Object `add` and `delete` update
a variable while earlier snapshots stay unchanged. Hooks can use `contains`,
`keys`, `values`, `getBiggestInt`, and explicit getter defaults such as
`node.getInt(-1)`. The original no-argument scalar getters remain strict.
`getOrDefault` returns JSON null for a missing key. Use `get` to distinguish a
missing key from an explicit null. `pretty` formats through a temporary
stdlib tree. Mutable stdlib fields and reference identity are unavailable.

Decoded `cstring` values and table keys borrow read-only bytes from the
source snapshot. Keep that snapshot alive and unchanged while using them.
Use `string` for owned text. Untyped `pointer` values round-trip as integer
addresses without dereferencing. Never use an address from untrusted JSON.
Typed `ptr T` values require custom hooks.

## Typed JSON options

```nim
import thetos/jsonutils

type
  JobState = enum
    pending = 1
    complete = 5
  Job = object
    jobState: JobState
    elapsedSeconds: float

let job = Job(jobState: complete, elapsedSeconds: NaN)
let wire = job.toJson(ToJsonOptions(
  fieldCase: jfcSnake, enumMode: joptEnumString, nanAsNull: true))
assert wire == %*{"job_state": "complete", "elapsed_seconds": nil}
let decoded = wire.jsonTo(Job, Joptions(
  fieldCase: jfcSnake, enumInput: jeiString, nanAsNull: true))
assert decoded.jobState == complete
assert decoded.elapsedSeconds != decoded.elapsedSeconds
```

| `fieldCase` on encode and decode | JSON key for `HTTPServerID` |
|---|---|
| `jfcOriginal` (default) | `HTTPServerID` |
| `jfcSnake` | `http_server_id` |
| `jfcKebab` | `http-server-id` |
| `jfcCamel` | `httpServerId` |
| `jfcPascal` | `HttpServerId` |
| `jfcUpperSnake` | `HTTP_SERVER_ID` |

Field naming applies recursively to objects, variant tags and named tuples.
Map keys and keys written directly by custom hooks keep their spelling.
By default, decoding requires exact field and enum names. `Joptions(lenient: true)`
ignores ASCII case, underscores and hyphens, accepting mixed styles. Ambiguous
input names raise `ValueError`. Missing and extra keys still require their own
options. JSON syntax and numeric range checks stay strict.

Use `joptEnumInt` to always emit ordinals, including sparse enums, or
`joptEnumString` to emit display strings. The default `jeiEither` accepts
integers and strings (symbol or display name). Set `enumInput` to
`jeiInteger` or `jeiString` to require one representation.

With `nanAsNull`, NaN encodes as null and null decodes to NaN for a float.
The decoder still accepts `"nan"`. Infinities retain their string encoding.
For `Option[float]`, null always decodes to `none`, so enabling this option
loses the distinction between `some(NaN)` and `none`.

## Collection encodings

| Type | JSON form |
|---|---|
| `ImmStr`, `FlexStr` | String |
| `TrieVec`, `FlexVec`, `FlexDeque`, `TrieSet` | Array. Set order is unspecified. |
| `PriorityQueue` | Array in removal order, including duplicates. |
| `SortedSet` | Array in ascending order |
| `TrieMap` or `SortedMap` with string-like keys (`string`, `ImmStr`, `FlexStr`) | Object |
| `TrieMap` or `SortedMap` with other key types | Array of `[key, value]` pairs |
| `OrderedMap` | Array of `[key, value]` pairs in insertion order, including for string keys |
| `TrieMultiMap` | Array of `[key, value]` pairs preserving duplicates. |
| `TrieBag` | Array of `[item, positiveCount]` pairs. Decoding adds counts for repeated items. |
| `Box` | `[]` when empty, `[value]` when populated |


Standard sequences, arrays, sets, HashSet and OrderedSet use arrays.
Fixed arrays and positional tuples require matching lengths. Decoding into
an existing built-in set includes the supplied elements. Tables with string
keys use objects. Tables with other non-string keys use key/value pairs.
A StringTableRef includes its comparison mode and table.

## Scalar conversions and errors

Integer conversions check the destination range. Unsigned targets reject
negative values. Large unsigned values that
exceed BiggestInt use raw numeric text and render without quotes. A char
uses its ordinal. Distinct types use their base representation unless a
hook overrides it. Non-null references decode into newly allocated values.

Invalid enum values, missing required fields, unexpected keys, incompatible
node kinds and wrong tuple or array lengths raise `ValueError`. These typed
checks are separate from parsing the input text. Match `JsonParsingError`
first when reporting syntax and conversion failures separately.

See the [implementation](../src/thetos/jsonutils.nim), [typed hooks](../src/thetos/private/jsonhooks.nim),
[tests](../tests/tjsonutils.nim) and [benchmarks](benchmarks/benchmark_jsonutils.md).
