# PHALCON

```
@mastersthesis{Rasing2026,
  author       = {Stef Rasing},
  title        = {One Task at a Time: Task-Level Adaptation for Inductive Program Synthesis},
  school       = {Delft University of Technology},
  year         = {2026}
}
```

PHALCON is a program synthesis strategy that learns its own search guidance
during a single task. A property is a program of the task grammar that also
uses the candidate's output as an extra terminal, for example the length of the
output or its first character. PHALCON alternates two steps: a genetic search
for programs that agree with the target outputs on every property selected so
far, and the selection of a new property that the target outputs satisfy but
almost none of the programs in the current population do. The loop stops when
it finds a program that produces the target outputs, or when it reaches its
property or time limits.

## How to run

```julia
import Random

import Garden.Phalcon: phalcon
import Herb: @csgrammar, IOExample, Problem, rulenode2expr

grammar = @csgrammar begin
    Start = Int
    Int = 0 | 1 | 2 | _arg_1
    Int = Int + Int
    Int = Int * Int
    Bool = Int == Int
end

problem = Problem([
    IOExample(Dict{Symbol,Any}(:_arg_1 => x), 2x + 1)
    for x in 1:5
])

result = phalcon(
    problem,
    grammar,
    :Start;
    target_module = @__MODULE__,
    property_types = [:Int, :Bool],
    rng = Random.Xoshiro(1234),
    timeout = 60,
)

println("solution: ", isnothing(result.solution) ? "none" : rulenode2expr(result.solution, grammar))
println("properties: ", length(result.properties))
println("failed property searches: ", result.failed_property_searches)
println("programs evaluated: ", result.programs_evaluated)
println("iterations: ", result.iterations)
```

For this problem the script prints:

```
solution: 1 + (_arg_1 + _arg_1)
properties: 1
failed property searches: 0
programs evaluated: 154
iterations: 2
```

The first genetic search does not find an exact solution, so one property is
selected before the second search succeeds.

## Files

| File | Contents |
| --- | --- |
| `evaluation.jl` | `output_interpreter` builds a rule-local interpreter with `HerbInterpret.make_rule_interpreter`, and `program_interpreter` a whole-program interpreter with `HerbInterpret.make_interpreter` (used for the property cost, as in the original). `evaluate_node!` evaluates one rule from the outputs of its children, gives `nothing` for an example on which the rule throws, applies a byte budget per node, and `with_outputs!` fills the `_val` field of every node of a program. |
| `enumeration.jl` | `OutputBank` enumerates programs bottom-up in increasing rule-cost order and keeps one program per distinct output vector and return type. Buckets are built one program at a time in the order of the original's `ResumableCostBasedBus`, and `enumerate_by_cost` can be bounded by a cost limit, an evaluation budget and a byte budget. |
| `properties.jl` | `property_grammar` extends a grammar with an output rule, `infer_output_type` resolves the output type of a start symbol, `Property` stores a property program and its target values, `select_property` searches for a property that few sample programs agree with and returns nothing without enumerating when the budget is zero or no property type has a finite expression, and `property_cost` turns a set of properties into a cost function. |
| `genetic.jl` | `GeneticIterator` maintains an output-diverse population ordered by cost, builds the initial population and extension bank from one bank over all grammar types, searches with `find_solution!` (each generation draws parents from the population as it was at its start, while children enter the population immediately), and recomputes or restarts the population with `update_cost!`. It also enforces the program-size and per-node output-size limits. |
| `genetic_operators.jl` | The genetic operators: subtree selection, path replacement, crossover, and the replace, delete, and insert mutations. Rebuilt ancestors reuse the cached outputs of unchanged subtrees. |
| `method.jl` | `PhalconResult` and the `phalcon` loop, which alternates genetic search, property selection, and cost updates until it finds a program or reaches its limits. |

## How the pieces fit

All searches share one evaluation model. `output_interpreter` gives every
grammar rule a compiled function, and `evaluate_node!` evaluates a rule only
from the cached outputs of its children. A program that is reused by the
genetic operators is therefore never evaluated again from scratch. The one
exception is the property cost: like the original, it runs each fixed property
program with the whole-program interpreter from `program_interpreter`, because
those programs are evaluated many times on new outputs and caching their nodes
would only cost copies.

`OutputBank` builds on that model. It constructs programs in increasing cost
order, evaluates each candidate once, groups candidates by return type, and
drops candidates whose output vector an earlier program of the same type
already produced (a cheaper one, or one of equal cost found first).
Property selection runs a `CostEnumerator` over the property grammar, whose
additional output rule stands for a candidate program's output. The target
outputs and the sampled population outputs are supplied through that rule.
Agreement between a property program and a sample is measured directly on the
enumerator's output vectors.

The genetic search uses the same interpreter and the same enumeration order. It
enumerates the extensions of every grammar type in one bank, in grammar order.
The population is ordered by a cost function that the loop replaces after every
property search. The genetic operators build new programs by replacing
subtrees, so only the ancestors of a changed subtree are evaluated again.

`phalcon` ties the parts together. It initializes the genetic iterator, then
repeats three steps: run the genetic search, select a new property from the
current population outputs, and update the genetic cost with all properties
found so far. A property search that finds nothing is counted as a failed
search, and both successful and failed searches count towards the property
limit. The deadline is checked between genetic batches and before every
property candidate, so a timeout ends the call without an exception.

## Correspondence with Rasing (2026)

The reference is Rasing (2026), "One Task at a Time: Task-Level Adaptation for
Inductive Program Synthesis".

| Component | Reference | Notes |
| --- | --- | --- |
| Properties, property programs, and agreement sets | Sections 2.2 and 4.1 | `Property`, `property_grammar`, and `select_property` compute agreement on the sampled population outputs. |
| Conditional sampling and property selection | Section 5.2 | `select_property` enumerates property candidates by increasing cost and selects the first candidate whose agreement is positive and at most the agreement threshold, or, when the evaluation budget runs out first, the candidate with the lowest positive agreement. |
| Genetic programming with property cost | Section 5.3 | `GeneticIterator` performs the population search, and `property_cost` supplies the cost derived from the current properties. |
| Full synthesis loop | Sections 5.4 and Algorithm 1 | `phalcon` alternates genetic search, property selection, and cost updates, and records the counts and limits in `PhalconResult`. |
| Shared output-cached evaluation | Section 5.3 support | The rule-local interpreter and the `_val` field of `RuleNode` evaluate each rule locally and reuse child outputs in the enumeration and the genetic operators. |

## Dependencies

This module needs `make_rule_interpreter` from HerbInterpret. It is added by
Herb-AI/HerbInterpret.jl#57, which is not merged yet.

The tests on SyGuS string tasks use the primitives from HerbBenchmarks branch
`standardize_plots`, which implement the SMT-LIB string semantics and never
throw.

## Known differences from the original implementation

This module puts Herb's conventions first and the original code second: it
changes the original's behaviour only where Herb's conventions or input checks
require it, and every such change is listed here.

The defaults of `phalcon` follow the paper's experiments (population 100, no
limit on the number of properties). The comparison below used the original
code's benchmark configuration instead:
population 20, 2000 candidates, 10 stagnant generations, extension cost 1,
program size 50, 20 properties, 10,000 property evaluations, agreement
threshold 1, restart on property, rule cost 1 for every `Expr` rule and 0
otherwise, a 1 MiB output budget per genetic node and a 21 MiB output budget per
property program. On all 124 `PBE_SLIA_Track_2019` tasks, 5 runs and 2,245
folds, each run with the original's split and seed, both implementations give
the same solved flag, program evaluations and property evaluations on every
fold.

Changes for Herb's conventions:

- Outputs are cached in the `_val` field of a `RuleNode` instead of in a node
  type that also stores how often every rule occurs in the program. Programs are
  therefore compared structurally instead of by identity; this gives the same
  result unless an output is not equal to itself (`NaN`, `missing`).
- The property grammar derives its output type from the start symbol, while the
  original takes the type from its first rule. Both are the same type on SyGuS
  grammars; the original only works on grammars of that shape or on grammars
  whose rules all have the same return type.
- Timeouts return the usual result instead of throwing an exception. Deadlines
  use `time()` instead of a monotonic clock. Cancellation is cooperative:
  initialization, the enumeration bank, `evaluate_node!` and the genetic
  operators are not interrupted, so the timeout is not a hard execution limit.
  After a timeout no further property search starts, and an interrupted
  property search returns no property, as in the original, where the
  exception ends the search.
- Costs are stored as `Float64` instead of `Number`.

Input checks and defaults (no run the original completes is changed):

- Negative rule costs, a `rule_costs` vector of the wrong length, cycles of
  zero-cost rules and property types missing from the grammar throw an
  `ArgumentError`.
- The genetic operators return the unchanged program when it has no subtree
  they apply to. The original does not handle these cases.
- Missing rule costs default to 1 for every `Expr` rule and 0 otherwise, and a
  `GeneticIterator` initializes itself on first use.
- `phalcon` limits property outputs to 21 MiB by default, where the original's
  `phalcon` default is unlimited (its property search alone defaults to 21 MiB).
  The genetic bank uses the iterator's `max_output_bytes` (default 1 MiB, the
  original's fixed value).

Shared with the original:

- Observational equivalence compares 64-bit hashes of output vectors, not the
  vectors themselves. A hash collision would drop a program with a new output
  vector, so the search could miss a solution, but it never returns a wrong
  program. On all 124 `PBE_SLIA_Track_2019` tasks (task and property grammar,
  200,000 candidates each, 49.6 million candidates, 7.9 million distinct output
  vectors) no collision occurred.
- The property search is bounded by a budget of 10,000 evaluations, not by the
  maximum property size of the paper (Table 6.1).
- Output sizes are limited by fixed budgets of 1 MiB for the genetic search and
  21 MiB for the property search. The paper prunes values larger than twice the
  largest input or output (Section 6.1).

Other differences:

- With an evaluation budget of exactly zero, the enumerator can still yield
  programs it has already built in the current cost level. This needs
  zero-cost rules inside the property types, which SyGuS grammars do not have.
- The original's ARC property grammar, `prune_node_by_output` pruning, ancestry
  tracking, the optional property cost limit (`max_property_cost`), the extra
  initial-population programs above `max_extension_cost`
  (`max_initial_population_size`), and the batch and domain PHALCON variants are
  not ported.

## Improvements over the original

The commits from "Cache the property cost per output vector" on improve on the
original. The first three make the search faster. They change no search
decision for outputs whose types a property cannot tell apart, and on the
benchmark every solution and every count is identical to the original. The
fourth only removes evaluations that observational equivalence always rejected,
but it can still change which property is chosen. The last three fix problems of
the original and do change behaviour.

- **Property cost cache:** the cost of an output vector is computed once per
  property set, because the genetic search offers the same outputs many times.
  Outputs that are `isequal` share one entry, so `1` and `1.0` get the same
  cost even when a property tells them apart.
- **Output size bound:** an exact `Base.summarysize` traversal runs only when a
  cheap upper bound for vectors of strings and inline values exceeds the limit.
- **No temporary arrays in the genetic search:** inputs and targets are stored
  once, the population is searched by cost without building a cost array, and the
  applicable mutations are found without listing all subtrees.
- **Terminals only at their own cost:** the bank no longer rebuilds every terminal
  at every higher cost, where observational equivalence always rejected it. The
  bank holds the same programs. Under a property evaluation budget the saved
  evaluations let the property search reach candidates the original never saw,
  so the chosen property and then the solution can differ for the same seed.
- **Parents from the whole population:** when no population member has children,
  for example when all costs are 0 on a small grammar, parents are drawn from the
  whole population. The original throws `ArgumentError("The selection pool is
  empty")`. Runs that have members with children draw parents as before.
- **No repeated properties:** a property that was already selected is skipped in
  later property searches, as the paper treats the property set as a set. The
  original can select it again, which doubles its weight in the property cost and
  uses one of the `max_properties` slots. This can change which property is
  selected.
- **A failing example gives `nothing`:** when a rule throws on some examples,
  only those examples get the output `nothing`, and a property that throws on a
  candidate output counts as a disagreement. The original lets the exception end
  the whole search, so it can only run DSLs whose primitives never throw (such as
  the SMT-LIB string semantics). Runs without exceptions are unchanged.
