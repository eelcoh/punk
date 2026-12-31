//! The design rules the punk check layer enforces on top of Roc, each with a
//! stable error code. The code starts the error message (`P101: ...`) and is
//! in `Diagnostic.code`, so tools and agents can recognise an error without
//! reading its text. A code never changes meaning; a rule that goes away
//! keeps its number unused.
//!
//! | Code | Rule |
//! |------|------|
//! | P001 | any other punk syntax error (given by `punk check --json`, src/punk/roc/json.zig) |
//! | P101 | `crash` only inside an `expect` test |
//! | P102 | `dbg` only inside an `expect` test |
//! | P103 | a module of the program is a `.punk` file: Roc code comes in as a package |
//! | P104 | an `expect!` test (with effects) is in the app module of a server app |
//! | P105 | `Secret.fromText` only inside an `expect` or `expect!` test |
//! | P106 | equality and hashing are structural: a module can't define `isEq` or `toHash` (ADR 0035) |
//! | P107 | a module that `[arithmetic]` in `punk.toml` makes strict has no arithmetic that can fail: overflow, division by zero, a conversion that doesn't fit (ADR 0036) |
//! | P201 | what a module exposes has a type annotation |
//! | P301 | the SQL of `Sql.query` is text written in the program |
//! | P303 | the SQL of `Sql.query` names tables and columns of the program, its parameters have the types of the columns they meet, and it doesn't change settings or the role |
//! | P304 | the indexes and validator of a Mongo collection are declared with it, in one module of the program (`Mongo.index`, `Mongo.unique`, `Mongo.validate` with a decoder punk can read), and are what `mongo.json` says |
//! | P302 | the names of Mongo collections and fields (`Mongo.collection`, `Filter.*`, `Update.*`, `Mongo.sortBy`, `Mongo.lookup`, `Mongo.group`, ...) are text written in the program |
//! | P401 | a `table` has a row type that can be stored, a key it has, and says who may read, insert, update and delete; no two tables have one name in the database |
//! | P402 | a query is a pipeline from a table, and its functions can run in the database |
//! | P403 | a query uses columns the table has, with values of their type |
//! | P404 | a query only does what the table's policy allows, and `Db.runAs!` only where a policy looks at the user |
//! | P405 | the tables are what the last version of `schema.sql` says, or a `migrate` says how their rows change |
//! | P501 | the program does only what its `punk.toml` allows: the platform's clock, randomness, log, key-value store and files, and the Postgres tables (with their operations) and Mongo collections it names |
//! | P502 | `punk.toml` is one punk can read: its tables, keys and values are the ones it knows |
//! | P503 | a `server` app with an inline `app [...]` header has a `punk.toml` manifest next to it |
//! | P504 | a Postgres query's IR is listed in the app's `.punk/capabilities.json` |
//! | P505 | the app has one `capabilities.json`: not both `.punk/capabilities.json` and the old one next to its main file (ADR 0029) |
//! | P507 | explicit app routes do not collide with the host probe paths in [server] |
//! | P508 | app code does not call internal platform building blocks (`Cmd.fetch`, `Cmd.ask`, `Cmd.zone`, `Cmd.page`, `Cmd.work`, `Sub.every`, `Sub.onFragment`, `Sub.onResize`, `Mongo.runFind!`) directly: use the module that wraps them |
//! | P506 | the Postgres query renderer can render the app's manifest |
//! | P601 | the program doesn't use a part of a platform that was removed: the tui platform's `View` (ADR 0027) |
//! | P602 | an import of a module with a dotted name (`Platform.Element`) is used by its last part (`Element.text`) only when it says so: `import Platform.Element as Element` (ADR 0029) |
//! | P603 | (a warning, for one release) the app's `capabilities.json` is in `.punk/`, not in its old place next to the main file (ADR 0029) |
//! | P604 | what a builtin returns as a `Maybe` since v0.1.13 (`List.get`, `Dict.get`, `U64.fromStr`, ...) is not used as a `Result` (ADR 0037) |
//! | P701 | an import names a module that exists: in the project, the platform, a package (ADR 0029) |
//! | P702 | a qualified name (`Catalog.entries`, `U64.toStr`) is defined in the module it names, a builtin one in Roc's builtins, and that module is imported or is a module of the program |
//! | P703 | a qualified name, or a name in `exposing`, is exposed by its module |
//! | P704 | an unqualified name (a value or a type) has exactly one meaning: no two imports expose it, and no import exposes a name the module defines itself |
//! | P705 | an import's alias does not hide another import or the module itself |
//! | P706 | a module of the program is inside the project (reserved; ADR 0029 step b) |
//! | P707 | the imports of the program have no cycle |
//! | P708 | a lowercase name that is not qualified is defined: locally, at the top level, by an `exposing`, or as one of Elm's basics (not checked yet in a module with an `exposing (..)` import) |
//! | P709 | a local binding does not shadow a top-level name or an exposed import |
//! | P710 | a name the program binds does not start with `punk_`, which the names the translator makes up do |
//! | P801 | workspace layout and membership are valid (no missing, duplicate, nested or escaping members, no nested workspaces, no bundled-name collisions, and each member has exactly one of `[app]` and `[package]`) |
//! | P802 | `[workspace].punk` is an exact release pin, no member overrides it, and the compiler matches it |
//! | P803 | workspace package dependencies resolve to a bundled package or a package member of the same workspace (never an app or an outside path; standalone projects cannot depend on a workspace member by path) |
//! | P804 | workspace member dependencies have no cycle |
//! | P805 | workspace libraries have no platform imports, grants, or app entry points, directly or transitively |
//! | P806 | the committed `.punk/capabilities.json` of a workspace app is what `punk check --schema` writes now, with the hash of each library it uses |
//!
//! P603 is a warning: `punk check` reports it and exits with 2, and the
//! program still builds and runs. A build doesn't report it. P602 was a
//! warning for one release (v0.1.11) and is an error since (ADR 0029 step d).

/// One rule of the punk check layer.
pub const Rule = enum {
    crash_outside_test,
    dbg_outside_test,
    roc_module,
    expect_fx_place,
    secret_from_text_outside_test,
    custom_equality,
    unproven_arithmetic,
    exposed_without_annotation,
    sql_not_literal,
    mongo_name_not_literal,
    sql_tables,
    mongo_schema,
    table_decl,
    not_in_database,
    query_type,
    not_allowed,
    migration,
    capability,
    manifest,
    missing_manifest,
    stale_query_manifest,
    query_render,
    health_route,
    platform_building_block,
    capabilities_place,
    removed,
    old_capabilities,
    short_import,
    maybe_as_result,
    unknown_module,
    unknown_name,
    not_exposed,
    ambiguous_name,
    alias_clash,
    outside_project,
    import_cycle,
    undefined_name,
    shadowing,
    reserved_name,
    workspace_layout,
    workspace_pin,
    workspace_dep,
    workspace_cycle,
    workspace_lib_purity,
    stale_record,

    /// The rule's stable code, such as `P101`.
    pub fn code(r: Rule) []const u8 {
        return switch (r) {
            .crash_outside_test => "P101",
            .dbg_outside_test => "P102",
            .roc_module => "P103",
            .expect_fx_place => "P104",
            .secret_from_text_outside_test => "P105",
            .custom_equality => "P106",
            .unproven_arithmetic => "P107",
            .exposed_without_annotation => "P201",
            .sql_not_literal => "P301",
            .mongo_name_not_literal => "P302",
            .sql_tables => "P303",
            .mongo_schema => "P304",
            .table_decl => "P401",
            .not_in_database => "P402",
            .query_type => "P403",
            .not_allowed => "P404",
            .migration => "P405",
            .capability => "P501",
            .manifest => "P502",
            .missing_manifest => "P503",
            .stale_query_manifest => "P504",
            .query_render => "P506",
            .health_route => "P507",
            .platform_building_block => "P508",
            .capabilities_place => "P505",
            .removed => "P601",
            .old_capabilities => "P603",
            .short_import => "P602",
            .maybe_as_result => "P604",
            .unknown_module => "P701",
            .unknown_name => "P702",
            .not_exposed => "P703",
            .ambiguous_name => "P704",
            .alias_clash => "P705",
            .outside_project => "P706",
            .import_cycle => "P707",
            .undefined_name => "P708",
            .shadowing => "P709",
            .reserved_name => "P710",
            .workspace_layout => "P801",
            .workspace_pin => "P802",
            .workspace_dep => "P803",
            .workspace_cycle => "P804",
            .workspace_lib_purity => "P805",
            .stale_record => "P806",
        };
    }
};
