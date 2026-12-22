# Documentation map

## Purpose and scope

These documents describe what the application does, how each feature is built and why, how it is verified and which limits remain. They describe the present implementation only.

## Functional behavior

| Path | Content |
| --- | --- |
| `README.md` | The checked-out branch |
| `docs/main-baseline.md` | The two original projects and the branch structure |
| `docs/build-and-validation.md` | Build stages, automated verification and the meaning of its results |
| `docs/documentation.md` | Rules for these documents and their inheritance |
| `docs/top-level-principles.md` | The governing principles of the project |
| `docs/upstream/README.md` | The README of the original application |
| docs/features | One document per feature, present where the feature is inherited |
| docs/branches | The README of every parent branch |

The feature documents are named udp-compatibility, traffic-statistics, background, server-control, settings-persistence, app-icon and integrated.

## Implementation and ownership

Each document has one owner: the branch that first contains it. Other branches receive it unchanged by merging. `docs/documentation.json` lists the parents and the own documents of a branch. A document about a feature describes the feature in its own branch; the integrated document describes what is different when the features are combined.

## Design rationale and resource cost

One owner per document avoids several edited copies of the same statement. Documents are not part of the application and have no effect on it.

## Verification contract

`Build/check_documentation.py` compares inherited documents with their owners and checks sections, links, named paths and commits. It cannot judge whether a statement is true; that remains part of a review.

## Operation and limitations

Start with the README of the branch, then read the document of the feature in question. The integrated document links to all features. A document that is correct in form is no evidence that a behavior was executed; every feature document states what was executed and what was not.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation rules](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/documentation.md)
