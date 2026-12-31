# Add a desktop language

Ship one UTF-8 JSON file in [the desktop resources](../../Sources/AidesDesktop/Resources). The file name is `Language.<tag>.json` with a canonical BCP 47 tag such as `pt` or `pt-BR`. Use a distinct native name for each variant. The picker, search, text direction and package verification all discover the file on the next build. No language registration or test list needs editing.

### Start a translation

Run these commands from the package root on macOS with Python 3, Node and Xcode. Work outside Resources until you have reviewed the translations.

```sh
resources=Sources/AidesDesktop/Resources
draft=$(mktemp -d)
python3 -I scripts/localization/validate.py "$resources" --template pt --name Português > "$draft/Language.pt.json"
```

The template includes every English value and generates the cardinal forms for the new language. Translate values, leaving keys unchanged. Delete unfinished entries to let them fall back. A minimal partial file looks like this.

```json
{
  "name": "Português",
  "messages": {
    "Language": "Idioma",
    "account.connectionCount": { "one": "[[1]] ligação", "other": "[[1]] ligações" }
  },
  "errors": {}
}
```

- Use the exact keys and value types in [Language.en.json](../../Sources/AidesDesktop/Resources/Language.en.json). Each key has one meaning. For instance, `analyticsComparisonResult.current` refers to a time period and `centerUpdateRow.current` refers to an existing value.
- Keep each numbered placeholder and its multiplicity. Reorder them as grammar requires. In a cardinal message `[[1]]` is the formatted number. Extra values begin at `[[2]]`. Every form takes the same parameters. Include `other` and translate the other applicable forms from the template.
- Keep `errors` separate. These keys are known complete host messages or whole templates. Preserve scope, recipient, permission, denial, risk, time and negation. Check keyboard hints, accessibility labels, narrow layouts and mixed-direction text with file names and numbers.
- Never translate identifiers, protocol parameters, user input or stored content. Components supply their own translations. macOS permission prompts use separately reviewed `scripts/macos/Resources/<tag>.lproj/InfoPlist.strings` files. The OS controls their language.

### Check and package

Copy the edited file once. Use a clean build output for a removal or rename so a stale resource cannot hide the change. In the Aides workspace use the dependency-lock wrapper for local tests.

```sh
cp -n "$draft/Language.pt.json" "$resources/"
python3 -I scripts/localization/validate.py "$resources" --source "$PWD/Sources/AidesDesktop"
python3 -I scripts/localization/test_validate.py
AIDES_LANGUAGE_TEST_EXTRA=pt ../with-aides-lock swift test --no-parallel --filter 'DesktopLanguageTests|DesktopLocalizationTests'
```

The default check reports missing translations. Add `--complete` to require full coverage. The validator rejects malformed files, duplicate keys, invalid tags, unknown entries and mismatched parameters. It cannot certify the meaning of a translation. In a built application, pass the path to `Contents/Resources/Aides_AidesDesktop.bundle` through `AIDES_LANGUAGE_TEST_BUNDLE` to verify the shipped files against the same build. Package verification also compares the source and staged files byte for byte. Installed apps read their signed bundle. Build a new copy to pick up a change.

The welcome screen previews the primary macOS language. A first successful workspace connection saves the matching concrete language on that device. An explicit choice takes effect immediately, even if it matches the preview. Older automatic preferences resolve once. An unmatched primary language selects English. Each missing string falls back through the applicable script and base language to English. Traditional Chinese skips bare Chinese and Simplified Chinese.

### Add interface text

Define a key and its English value in the English catalog. Reuse an existing key only for the same meaning. Use `L10n.text("Current", id: "analyticsComparisonResult.current")` when a short label needs context. Swift interpolation in `L10n.text` produces numbered placeholders. Use `L10n.plural("account.connectionCount", count: count)` for cardinal choices. Keep all numeric and date values typed until display. Look up text when the UI renders so language changes preserve work in progress.

Use `--source "$PWD/Sources/AidesDesktop" --inventory` to get a JSON Lines inventory of static references, dynamic uses and review sites. Review dynamic IDs against the values their code can actually produce. The scan only checks what it can establish from source.
