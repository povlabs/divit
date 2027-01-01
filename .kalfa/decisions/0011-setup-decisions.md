# Setup decisions

## Apple devices only

Divit runs on iPad first, and on iPhone and Mac through the same code. It uses Apple's PencilKit for ink, so Android, Windows or web would need a rewrite. The owner accepts this because the first users all have iPads.

## A separate repo, not a GitHub fork

Divit starts from OwlLuna's full history in a normal repo, with OwlLuna as the `upstream` remote, because GitHub does not let a fork of a public repo become private and the source may close later. The cost is no automatic link to the original, so the README and the app must credit it, and every version keeps the MIT notice.

## Public to read, all rights reserved

The repo is public so GitHub Actions can run Mac builds and tests at no cost, not to get outside help. Divit's own work is all rights reserved, because the app may be sold later. OwlLuna's parts keep the MIT License, so others can still reuse those.
