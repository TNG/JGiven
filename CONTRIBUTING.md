# Contributing

Contributions are very welcome. There are different ways you can contribute:

1. Improve the documentation
    * The JGiven documentation is written in AsciiDoc and is located in the `docs` folder.
1. Fix/implement known issues
    * Issues with the label [help wanted](https://github.com/TNG/JGiven/labels/help%20wanted) would be the ideal candidate for that.
1. Come up with new ideas for improving JGiven
    * If you have an idea how JGiven can be improved, just open a new issue and describe your idea.
1. Report bugs
    * If you find a bug in JGiven, please open a new issue.

If you want to contribute code or documentation please follow the following workflow:

1. Fork the project
2. Create a new feature branch with your contribution (not needed for documentation improvements)
3. Implement your great new feature or bug fix
4. Provide a DCO for your contribution
5. Create a pull request

## System Requirements

* JDK 21 (`JAVA_HOME` and `PATH` should be set accordingly)
* Gradle (is automatically downloaded by the `gradlew` script)
* Android SDK if you want to build the `jgiven-android module`
    - Setting `ANDROID_SDK_ROOT` and `ANDROID=true` env variables is required

## Building and Testing JGiven

After you have cloned the Git repository execute the following command to build and test JGiven:

```
./gradlew test
```

## Code Formatting

Please follow the code format of existing code. Do never reformat a file!
You can ensure the correct code formatting by using the provided checkstyle formatting file ./checkstyle.xml

## Publishing a GitHub Release

With Bash, `jq`, and curl 7.76.0 or newer installed, provide `RELEASE_TOKEN`
(or `GITHUB_TOKEN` as a fallback) through your environment or CI secret store.
The token needs permission to write repository contents so it can create releases
and discover drafts. Do not enable shell tracing when supplying secrets.

```bash
read -p "RELEASE_TOKEN: " -s RELEASE_TOKEN # or any other secure way to provide the token;
RELEASE=true bash scripts/publishReleaseOnGithub.sh --version=1.2.3
```

The script adds the `v` tag prefix. Omitting `RELEASE=true` creates a
draft instead of a published release. Rerunning skips an already published release
successfully; an existing draft fails and must be published or deleted manually.
API failures stop the script without proceeding to publication.
The release body includes the Markdown content under the matching
`# Release v<version>` heading in `CHANGELOG.md`, up to the next top-level heading.
Creation fails if that section is missing or empty. An already published release
is still skipped without requiring local changelog content.
The legacy `--credentials=username:token` option remains supported with a
deprecation warning, but exposes credentials in process arguments. Environment
tokens take precedence over this option.

## Releasing JGiven

The release mechanics live in `scripts/` and are the single source of truth for
the release workflow in `TNG-release/JGiven-Release`:

* `scripts/release.sh` - the phase-selectable release driver. The historical
  `scripts/release.sh <version>` order (bump, verify, tag, publish, push) is
  still the default; the workflow uses `--version=<v> --through=push` and
  `--phase=publish`.
* `scripts/release-preflight.sh` - the read-only existence preflight (tag,
  Maven Central, plugin portal, GitHub release, gh-pages post, changelog,
  version ordering).
* `scripts/source_files/version_compare.py` - the canonical version grammar
  and ordering (three numeric components, optional `-`-prefixed pre-release
  suffix; no `v` prefix) used by the release scripts and the preflight.
* `scripts/publishSite.sh` - the single gh-pages writer (javadoc, user guide,
  JGiven report, snapshot report and release post in one commit).
* `scripts/publishReleaseOnGithub.sh` - the GitHub release.
* `scripts/publishJGivenReports.sh --build-only` - the report build used by the
  workflow's `docs-report` job.

`scripts/release-capabilities` is the capability contract. Read it from a
pinned commit; never invoke `release.sh` on an old branch to discover what it
supports:

```bash
git show <commit>:scripts/release-capabilities
# or
scripts/show-release-capabilities.sh --commit=<commit>
```

Mechanics always come from the released commit. There is deliberately no
"tooling ref" input: it would run code that does not match the branch being
released and would widen the trust boundary.

Credentials are supplied through the environment only (`ORG_GRADLE_PROJECT_*`
for Central and signing, `GRADLE_PLUGIN_RELEASE_KEY`/`_SECRET` for the plugin
portal, `RELEASE_TOKEN`/`GITHUB_TOKEN` for GitHub, `GH_TOKEN` for preflight API
reads). The phased scripts never pass a secret as a `-P` argument or in a URL;
the plugin credentials are written to a mode-0600
`GRADLE_USER_HOME/gradle.properties` that the scripts remove again. The
currently deployed monolith still clones with a token-bearing URL during the
transition window; the scripts never print that URL, and the release-repo PR
retires it. Every script header documents its usage, its environment contract
and its exit codes.

A local phased release can be inspected without writing anything:

```bash
scripts/release.sh --version=1.2.3 --phase=resolve
scripts/release.sh --version=1.2.3 --through=push --dry-run
```
