## Shared-reference-count implementation and internal helpers of FlexVec and FlexDeque.

{.feature: "untyped", feature: "lenientnils".}
from ./nimonybox import nonEmptyBoxValue

import std/[hashes, options, typetraits]
import ./core
include ./compat2
import ../trievec
from ../box import Box, isEmpty, `[]`

type RcCount = DefaultRc

include ./flexvecimpl
