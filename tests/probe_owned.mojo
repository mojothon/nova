from std.memory import ArcPointer
from std.collections import List

struct Node(Copyable, Movable):
    var kind: Int
    var arr: List[ArcPointer[Node]]
    var keys: List[String]
    var vals: List[ArcPointer[Node]]

    def __init__(out self):
        self.kind = 0
        self.arr = List[ArcPointer[Node]]()
        self.keys = List[String]()
        self.vals = List[ArcPointer[Node]]()

    def copy(self) -> Self:
        var out = Self()
        out.kind = self.kind
        for i in range(len(self.arr)):
            var copied = _copy_node(self.arr[i][])
            out.arr.append(ArcPointer[Node](copied^))
        out.keys = self.keys.copy()
        for i in range(len(self.vals)):
            var copied = _copy_node(self.vals[i][])
            out.vals.append(ArcPointer[Node](copied^))
        return out^

def _copy_node(x: Node) -> Node:
    return x.copy()

def main() raises:
    var n = Node()
    var c = Node()
    c.kind = 42
    n.arr.append(ArcPointer[Node](c^))
    var n2 = n.copy()
    print(n2.arr[0][].kind)
