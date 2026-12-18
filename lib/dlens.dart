/// Fast syntax-only CLI public-API graph and contract navigator for Dart and
/// Flutter packages.
library;

export 'src/cache.dart'
    show
        CacheInfo,
        CachedPackage,
        cacheFilePath,
        cacheVersion,
        clearCache,
        defaultCacheDir,
        inspectCache,
        packageStamp,
        readPackageCache,
        writePackageCache;
export 'src/cli.dart' show dlensVersion, runCli, runCliAsync;
export 'src/graph.dart'
    show
        GraphLinkMode,
        GraphResult,
        HierarchyResult,
        buildGraph,
        buildGraphAsync,
        buildHierarchy,
        linkEdges,
        parseSourceSymbols;
export 'src/index.dart' show SymbolIndex;
export 'src/member_docs.dart' show SymbolMemberDocs, extractMemberDocs;
export 'src/model.dart' show ApiSymbol;
export 'src/packages.dart'
    show
        PackageSelection,
        ResolvedPackage,
        findPackageConfig,
        findPubspec,
        readPackageConfig,
        selectPackages;
export 'src/query.dart'
    show
        ParsedQuery,
        SearchOptions,
        ShowMissing,
        ShowResult,
        matchQuery,
        parseSearchArgs,
        resolveShowTargets,
        searchGraph,
        suggestions;
export 'src/render.dart'
    show cacheInfoReport, compactGraph, searchReport, showReport, treeReport;
export 'src/setup.dart'
    show
        SetupAction,
        SetupEditResult,
        SetupFileOutcome,
        applySetupSection,
        renderSetupBlock,
        runSetupForFile,
        setupEndMarker,
        setupStartMarker;
export 'src/surface.dart'
    show
        BarrelReach,
        ExportFilter,
        FileSurface,
        PackageSurface,
        ParsedFile,
        tracePackageSurface;
