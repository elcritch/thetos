# Exception helpers adapted from nim-lang/nimony's src/lib/compat2.nim.
# Copyright (c) 2026 Andreas Rumpf. MIT license.
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

# Include this file wherever the custom pragma is used. Nim pragmas are local
# to the module that declares them.
when defined(nimony):
  from std/syncio import quit

  {.pragma: canRaise, raises.}
  {.pragma: canHaveSideEffects, sideEffect.}

  template onRaiseQuit(call: untyped): untyped =
    try:
      call
    except:
      quit "FAILURE: " & astToStr(call)

else:
  {.pragma: canRaise.}
  {.pragma: canHaveSideEffects.}

  template onRaiseQuit(call: untyped): untyped {.used.} =
    call
