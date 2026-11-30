## A plain Roc module that uses the punk module Sums.punk of the same
## package: to Roc, a punk module is an ordinary module, with snake_case
## names.
import Sums

Report := [].{
    summary : List(I64) -> Str
    summary = |xs| "sum of squares ${Sums.sum_of_squares(xs).to_str()}, sum ${Sums.add(1, 2).to_str()}"
}
