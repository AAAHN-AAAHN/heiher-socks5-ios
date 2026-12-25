# Documentation rules

## Purpose and scope

The documents record supported systems, installation environments, exact behavior, reasons, conditions of use, evidence and known limits of the present implementation. These rules keep them uniform and keep every copy in the branch structure equal to its owner's text.

The original README, the license and the governing principles are kept verbatim and are exempt from the style rules.

## Functional behavior

- Every document has the same seven sections in the same order as this one.
- The text describes the final implementation: what it does, how, why, at which cost and with which limits. Dates, version history, changes and comparisons with earlier versions are left out.
- Minimum system, target environment, build environment and executed environment are stated separately. Behavior that was not executed is never described as verified.
- Minor presentation details and statements that only repeat another document are left out.
- A branch contains the documents of all its parents unchanged. Its own README describes its own composition and has an identical copy as its feature document.
- A parent's README is kept under docs/branches with the branch name, because its original path is used by the child.

## Implementation and ownership

`docs/documentation.json` is the manifest of a branch:

| Key | Meaning |
| --- | --- |
| `branch` | Name of the branch |
| `parents` | Each parent branch with the merged commit |
| `frozen_source` | Commit whose files, except documents, are the final code |
| `owned_documents` | Documents of this branch |
| `readme_mirror` | Feature document that equals the README |

UDP compatibility is the parent of traffic statistics and background, server control the parent of settings persistence. UDP compatibility, server control and app icon inherit main. The integrated release inherits all six features.

`Build/check_documentation.py` verifies the manifest, the exact copies, the sections and the references. Links to the repository name a branch and are resolved against the merged commit of that branch; only the branch itself and its ancestors can be linked. Every other file must equal the frozen commit, so a commit that changes documents cannot change code.

## Design rationale and resource cost

Exact copies let a detached checkout contain its complete documentation without a second edited version. The frozen commit separates work on documents from work on code: the verified code stays recognizable when only its explanation improves. Checking takes a few seconds, the test of the checker up to a minute, both only during verification.

## Verification contract

`Tests/documentation_contract.py` creates temporary copies of the branch with one damage each, for example a changed parent document, a missing section, broken Markdown, reference, automatic and HTML links, a date, an unknown commit, or changed code, and requires the matching rejection. It also requires the undamaged branch to pass.

External links are checked for their form only. Whether a statement matches the code needs a reader.

## Operation and limitations

Commit code first. Then update the documents, set `frozen_source` to the code commit and `parents` to the merged parent commits, copy changed parent documents, and commit again. Work from parents to children, because every child records the final commit of its parents.

Run `python3 Build/check_documentation.py` in a clone with complete history. The check needs the parent commits as Git objects; an unpacked source archive cannot be checked.

## Related documents

- [Shared baseline](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/main-baseline.md)
- [Build and verification](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/build-and-validation.md)
- [Documentation map](https://github.com/AAAHN-AAAHN/heiher-socks5-ios/blob/main/docs/README.md)
