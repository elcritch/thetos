type
  Base* = object of RootObj
    id*: int

  Settings* = object of Base
    name*: string
    retry: int = 3

  Shape* = object
    case circular: bool
    of true:
      radius*: float
    else:
      side*: float

proc retries*(settings: Settings): int =
  settings.retry

proc roundShape*(): Shape =
  Shape(circular: true, radius: 2.0)

proc squareShape*(): Shape =
  Shape(circular: false, side: 5.0)
