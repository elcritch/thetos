## Record types for ttrierecord.nim's cross-module tests.
import thetos/trierecord

type
  Base* = object of RootObj
    id*: int

  Account* = object of Base
    owner*: string
    tags*: seq[string] = @["new"]
    secret: int = 7

  Opaque* = object
    hidden: int

# Generated in this module: `secret` gets accessors that are not exported.
declareTrieRecord(Account)

proc secretOf*(r: TrieRecord[Account]): int =
  r.secret

proc withSecret*(r: TrieRecord[Account], value: int): TrieRecord[Account] =
  result = r
  result.secret = value
