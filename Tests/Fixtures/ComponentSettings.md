# Declare settings on a component entry

Start with the [working package](ComponentSettings/component.json). It uses synthetic
data, a read-only storage operation and a small localized page. The example exercises
configuration storage and validation. Reading books does not consume every example
preference.

1. Follow `connectors[].entry` from the manifest to [connectors/reading.json](ComponentSettings/connectors/reading.json).
   Put the object schema in that file's `configuration`. Activation and manual
   binding edits use the same fields. For a configurable view or widget, use the
   schema on that entry. Keep its kind and ID together when identifying it.
2. Put per-run values in the operation's `input`. Here the automation editor
   offers `limit` with an initial value of 5 and accepts integers from 1 to 50.
   A template can supply input values for an allowed operation. It cannot
   authorize the operation. A Skill and a manifest-level field do not create
   entry controls.
3. Use short titles. Add a description for a constraint or consequence the
   control cannot show. In this package [the v3 page](ComponentSettings/views/guide.json)
   enables localized connector titles and descriptions. Compare [English](ComponentSettings/locales/en.json)
   and [Simplified Chinese](ComponentSettings/locales/zh-Hans.json). Translate
   display text and keep keys, IDs, enum values and defaults stable.

## Choose the stored value

| Need | Declaration in `configuration.properties` | Example stored value |
| --- | --- | --- |
| Text or an ID with leading zeros | `"type":"string","minLength":1` | `"007"` |
| On or off | `"type":"boolean","default":false` | `false` |
| Signed count | `"type":"integer","minimum":-30,"maximum":30` | `-4` |
| Fraction | `"type":"number","minimum":0,"maximum":1` | `0.5` |
| Exact decimal | `"type":"string","format":"decimal","scale":2` | `"12.50"` |
| One choice | `"type":"string","enum":["A4","A5"]` | `"A5"` |
| Several choices | `"type":"array","items":{"type":"string","enum":["ISBN","ISSN","DOI"]}` | `["ISBN","DOI"]` |
| Free text list | `"type":"array","items":{"type":"string"},"maxItems":10` | `["Journal"]` |
| Calendar day | `"type":"string","format":"date"` | `"2028-02-29"` |
| Instant | `"type":"string","format":"date-time"` | `"2028-02-29T08:30:00Z"` |
| One or more datasets | `"type":"string","format":"dataset"` or use this schema as array `items` | Selected ID or array of selected IDs |

List required keys in the parent object's `required` array. Leave an unchosen
optional date absent. A default is a starting value for a new draft. Omitting
a field, storing `false` and storing `0` have different meanings.

Use reference formats such as `dataset`, `account`, `credential` and `resource`
only where the host offers eligible choices. The editor stores opaque IDs.
Never put credentials or a default grant in a form. Recheck expired choices
before saving. The v1 shape excludes `order`, `group`, `optionLabels` and
a format named `connection`. No layout script is needed.

## Verify

From the app repository, with the component CLI checkout available locally,
run the following commands. Set `AIDES_COMPONENT_CLI` to the CLI's absolute path.

```sh
node "$AIDES_COMPONENT_CLI" validate Tests/Fixtures/ComponentSettings
node "$AIDES_COMPONENT_CLI" locales Tests/Fixtures/ComponentSettings
../with-aides-lock swift test --filter 'ComponentSettingsPackageTests|ComponentConfiguration'
```

The package tests check both schema and value errors, preview before activation,
and the values read back after reopening. The example lives outside the
production catalog. Installing a package or granting access is unnecessary.
