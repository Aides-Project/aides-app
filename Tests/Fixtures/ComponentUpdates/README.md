Use the same synthetic [Writing source and license](../ComponentContract/README.md) as the contract suite.
Unpack writing.zip, change only the manifest version to 1.0.1, and run the pinned public CLI package command.
For 1.0.2 change the version again and append a blank line followed by “Preserve punctuation.” and a newline to SKILL.md.
The release transport, repository identifiers, and organization status in these tests are simulated.

Run `python3 translations.py` here to rebuild the localized View archives.
1.0.1 replaces English display text and adds Chinese. 1.0.2 also changes
the View definition, so it must wait for explicit review. No live keys are used.
