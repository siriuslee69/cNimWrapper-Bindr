## Must NOT compile: one owner in two hands.
import kitchen
var a = newOven(1)
var b = a
heat(a, 1)
heat(b, 1)
