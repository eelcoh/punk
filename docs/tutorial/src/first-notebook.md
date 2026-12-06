# What’s left to buy?

The bread is already in the basket. Tick **Milk is in the basket** to see
what’s left on the shopping list.

<div class="shopping-demo">
  <form id="shopping-input" hidden>
    <label><input id="milk-bought" type="checkbox"> Milk is in the basket</label>
    <button type="submit" id="shopping-retry" hidden>Try again</button>
    <span id="shopping-status" role="status"></span>
  </form>
  <strong>Still to buy</strong>
  <ul id="shopping-results" aria-live="polite">
    <li>Milk</li>
    <li>Apples</li>
  </ul>
</div>

## The Punk function

Each `Item` has a name and a bought flag. `stillToBuy` takes a list of items
and returns a list of names. The pipe feeds the list through `List.filter`
to keep the items that pass `isUnbought`, then through `List.map .name`
to take their names.

```punk
{{#include ../browser/ShoppingList.punk:still-to-buy}}
```

[Open the notebook editor](notebook.md) to write your own cells, or
[start the language tutorial](introduction.md).

<script type="module" src="browser/shopping-list.mjs"></script>
