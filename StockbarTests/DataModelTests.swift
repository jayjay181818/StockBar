import Observation
import XCTest
@testable import Stockbar

@MainActor
class DataModelTests: XCTestCase {
    
    var dataModel: DataModel!
    private var originalRefreshInterval: Any?
    
    override func setUp() async throws {
        try await super.setUp()
        originalRefreshInterval = StockbarRuntimeStorage.userDefaults.object(forKey: "refreshInterval")
        dataModel = DataModel(
            currencyConverter: CurrencyConverter(refreshOnInit: false, loadHistoryOnInit: false),
            startRuntimeServices: false
        )
    }
    
    override func tearDown() async throws {
        dataModel = nil
        if let originalRefreshInterval {
            StockbarRuntimeStorage.userDefaults.set(originalRefreshInterval, forKey: "refreshInterval")
        } else {
            StockbarRuntimeStorage.userDefaults.removeObject(forKey: "refreshInterval")
        }
        try await super.tearDown()
    }
    
    func testAModelThatIsNotTheAppsOwnStartsWithItsPortfolioSourceResolved() {
        XCTAssertTrue(
            dataModel.isInitialPortfolioSourceResolved,
            "Non-runtime models should not leave menu-bar synchronization permanently gated"
        )
    }

    func testRefreshIntervalIsClampedToTheSupportedRangeAndStored() {
        // Out-of-range values are pulled back, in the model and in what is stored.
        // The model writes the app's own store, which a test cannot swap for
        // one in memory, so the store is read once and after the first write:
        // on busy CI runners a real store has returned a value just replaced.
        let range = RefreshService.refreshIntervalRange
        dataModel.refreshInterval = range.upperBound * 10
        XCTAssertEqual(dataModel.refreshInterval, range.upperBound)
        XCTAssertEqual(
            StockbarRuntimeStorage.userDefaults.object(forKey: "refreshInterval") as? TimeInterval,
            range.upperBound
        )

        dataModel.refreshInterval = range.lowerBound / 2 + 1
        XCTAssertEqual(dataModel.refreshInterval, range.lowerBound)
        dataModel.refreshInterval = 300
        XCTAssertEqual(dataModel.refreshInterval, 300)
    }


    private func makeRealTimeTrade(_ symbol: String, units: String = "1", showInMenuBar: Bool = true) -> RealTimeTrade {
        var trade = Trade(name: symbol, position: Position(unitSize: units, positionAvgCost: "10"))
        trade.showInMenuBar = showInMenuBar
        return RealTimeTrade(trade: trade, realTimeInfo: TradingInfo())
    }

    func testDuplicateSymbolRowsAreFlaggedCaseInsensitively() {
        let first = makeRealTimeTrade("AAPL")
        let duplicate = makeRealTimeTrade(" aapl ")
        let other = makeRealTimeTrade("MSFT")
        dataModel.realTimeTrades = [first, duplicate, other]

        XCTAssertTrue(dataModel.hasDuplicateSymbol(first))
        XCTAssertTrue(dataModel.hasDuplicateSymbol(duplicate))
        XCTAssertFalse(dataModel.hasDuplicateSymbol(other))
    }

    // Good test: guards the fix for a half-typed ticker saved over a holding (2026-12-12).
    func testIncompleteTickerEditsNeverEnterTheSavedPortfolio() async {
        let holding = makeRealTimeTrade("MSFT")
        holding.realTimeInfo.currentPrice = 420
        dataModel.realTimeTrades = [makeRealTimeTrade("AAPL"), holding]
        for draft in ["", "   ", " aaPl ", "bad symbol", "-invalid", "^GSPC"] {
            XCTAssertNotNil(dataModel.symbolEditProblem(draft, for: holding), draft)
            XCTAssertFalse(dataModel.commitHoldingSymbol(draft, for: holding), draft)
        }
        await dataModel.flushPendingPersistence()
        XCTAssertEqual(dataModel.localPortfolioTradesForBackup.map(\.trade.name), ["AAPL", "MSFT"])
        XCTAssertEqual(holding.realTimeInfo.currentPrice, 420)
        XCTAssertNil(dataModel.symbolEditProblem(" brk.b ", for: holding))
        dataModel.realTimeTrades.removeLast()
        XCTAssertFalse(dataModel.commitHoldingSymbol("NVDA", for: holding), "A stale editor cannot restore a removed row")
    }

    // Good test: guards the fix for a broker-linked ticker editable once its valuation expired (2026-12-12).
    func testAStoredLinkLocksTheTickerEvenWithoutAFreshValuation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BrokerLinkStore(fileURL: folder.appendingPathComponent("links.json"))
        var snapshot = BrokerLinkStoreSnapshot.empty()
        snapshot.positions.append(BrokerLinkedPosition(
            brokerAccountKey: "demo", instrumentId: "1", displaySymbol: "MSFT", displayName: nil,
            providerTicker: "MSFT_US_EQ", manualSymbol: "msft", manualQuantityAtLink: 1,
            brokerQuantityAtLink: 1, manualAverageCostAtLink: nil, manualCurrency: nil,
            linkedAt: Date(), updatedAt: Date()
        ))
        try await store.replaceSnapshot(snapshot)
        let model = DataModel(currencyConverter: dataModel.currencyConverter, startRuntimeServices: false,
                              trading212BrokerLinkStore: store)
        let linked = makeRealTimeTrade("MSFT")
        let manual = makeRealTimeTrade("AAPL")
        model.realTimeTrades = [linked, manual]
        await model.reloadLinkedHoldingSymbols()
        XCTAssertNil(model.freshTrading212BrokerValuationSnapshot())
        XCTAssertTrue(model.positionFinancialFieldsReadOnly(for: linked))
        XCTAssertFalse(model.positionFinancialFieldsReadOnly(for: manual))
        XCTAssertFalse(model.commitHoldingSymbol("NVDA", for: linked))
        XCTAssertEqual(linked.trade.name, "MSFT")
        try await store.replaceSnapshot(.empty())
        await model.reloadLinkedHoldingSymbols()
        XCTAssertFalse(model.positionFinancialFieldsReadOnly(for: linked))
    }

    // Good test: guards the fix for Overview showing the wrong account for a shared ticker (2026-12-12).
    func testOverviewSelectionSurvivesAccountRowsBeingRebuiltAndReordered() {
        func holding(_ account: String) -> RealTimeTrade {
            RealTimeTrade(trade: makeRealTimeTrade("DEMX").trade, realTimeInfo: TradingInfo(),
                          sourceIdentity: "all|\(account)|asset", displayLabel: "DEMX · \(account)")
        }
        let rows = [holding("ISA"), holding("GIA")]
        let selection = rows[1].overviewHoldingID
        XCTAssertTrue(StockbarOverviewView.selection(in: rows, id: selection) === rows[1])
        let rebuilt = [holding("GIA"), holding("ISA")]
        XCTAssertTrue(StockbarOverviewView.selection(in: rebuilt, id: selection) === rebuilt[0])
        XCTAssertTrue(StockbarOverviewView.selection(in: rows, id: "removed") === rows[0])
    }

    // Good test: guards the fix for "Prices refreshed" shown when nothing was requested (2026-12-12).
    func testRefreshReturnsOnlyThisRequestsOutcome() async throws {
        let suite = TestDefaultsSuite.makeName("RequestOutcome-")
        defer { TestDefaultsSuite.remove(suite) }
        guard let defaults = InMemoryTestDefaults(suiteName: suite) else { return XCTFail("Cannot create test defaults") }
        let cache = CacheCoordinator(defaults: defaults)
        let network = FakeQuoteNetwork(results: [])
        let refresh = RefreshService(networkService: network, cacheCoordinator: cache, isConnected: { false })
        refresh.setDataModel(dataModel)
        dataModel.quoteRefreshStatus.record(attempted: 1, failures: [], at: Date())
        let offline = await refresh.performRefreshAllTrades()
        XCTAssertEqual(offline, .offline)
        let online = RefreshService(networkService: network, cacheCoordinator: cache, isConnected: { true })
        online.setDataModel(dataModel)
        let skipped = await online.performRefreshAllTrades(limitedTo: ["AAPL"])
        XCTAssertEqual(skipped, .skipped)
        dataModel.realTimeTrades = [makeRealTimeTrade("AAPL")]
        await cache.setSuccessfulFetch(for: "AAPL", at: Date())
        let cached = await online.performRefreshAllTrades(limitedTo: ["AAPL"])
        XCTAssertEqual(cached, .cached)
        await cache.recordProviderFailure(at: Date())
        let paused = await online.performRefreshAllTrades(limitedTo: ["AAPL"])
        XCTAssertEqual(paused, .cooldown)
        let requests = await network.requestedSymbols
        XCTAssertTrue(requests.isEmpty)
    }

    func testBlankAndHiddenRowsDoNotCreateMenuBarItems() {
        let blank = makeRealTimeTrade("   ")
        let hidden = makeRealTimeTrade("MSFT", showInMenuBar: false)
        let visible = makeRealTimeTrade("AAPL")

        let menuBarTrades = StockMenuBarController.menuBarTrades(from: [blank, hidden, visible])

        XCTAssertEqual(menuBarTrades.map(\.trade.name), ["AAPL"])
    }

    func testARefreshPassAppliesGoodQuotesAndKeepsTheOldPriceForAFailedOne() async throws {
        let suiteName = TestDefaultsSuite.makeName("RefreshPass-")
        defer { TestDefaultsSuite.remove(suiteName) }

        let network = FakeQuoteNetwork(results: [
            StockFetchResult(currency: "USD", symbol: "AAPL", shortName: "Apple", regularMarketTime: 1_700_000_000,
                             exchangeTimezoneName: "America/New_York", regularMarketPrice: 190,
                             regularMarketPreviousClose: 188, displayPrice: 190),
            // A failed quote: the script reports NaN prices.
            StockFetchResult(currency: nil, symbol: "MSFT", shortName: nil, regularMarketTime: nil,
                             exchangeTimezoneName: nil, regularMarketPrice: .nan,
                             regularMarketPreviousClose: .nan, displayPrice: .nan)
        ])
        let refresh = RefreshService(networkService: network, cacheCoordinator: CacheCoordinator(defaults: UserDefaults(suiteName: suiteName)!))
        refresh.setDataModel(dataModel)

        let failing = makeRealTimeTrade("MSFT")
        failing.realTimeInfo.currentPrice = 400
        failing.realTimeInfo.prevClosePrice = 395
        // TSLA is held but not asked for, so it must not be fetched or touched.
        dataModel.realTimeTrades = [makeRealTimeTrade("AAPL"), failing, makeRealTimeTrade("TSLA")]

        await refresh.performRefreshAllTrades(limitedTo: ["aapl", "msft"], force: true)

        let requested = await network.requestedSymbols
        XCTAssertEqual(requested.map { Set($0) }, [["AAPL", "MSFT"]], "one batch request for the two symbols asked for")
        let bySymbol = Dictionary(uniqueKeysWithValues: dataModel.realTimeTrades.map { ($0.trade.name, $0.realTimeInfo) })
        XCTAssertEqual(try XCTUnwrap(bySymbol["AAPL"]).currentPrice, 190, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(bySymbol["AAPL"]).prevClosePrice, 188, accuracy: 0.0001)
        XCTAssertEqual(try XCTUnwrap(bySymbol["MSFT"]).currentPrice, 400, accuracy: 0.0001, "a failed quote keeps the last price")
        XCTAssertEqual(dataModel.quoteRefreshStatus.attemptedCount, 2)
        XCTAssertEqual(dataModel.quoteRefreshStatus.failedCount, 1)
    }

    func testARefreshPassAppliesEveryQuoteBeforeOtherMainActorWorkRuns() async throws {
        // Views that observe the holdings redraw when the pass next lets the main
        // actor go. All of the pass's prices must be in place by then, or the main
        // window redraws once per symbol.
        let suiteName = TestDefaultsSuite.makeName("RefreshPassTogether-")
        defer { TestDefaultsSuite.remove(suiteName) }

        let symbols = ["AAPL", "MSFT", "NVDA"]
        let network = FakeQuoteNetwork(results: symbols.enumerated().map { offset, symbol in
            let price = 100 + Double(offset)
            return StockFetchResult(currency: "USD", symbol: symbol, shortName: symbol, regularMarketTime: 1_700_000_000,
                                    exchangeTimezoneName: "America/New_York", regularMarketPrice: price,
                                    regularMarketPreviousClose: 99, displayPrice: price)
        })
        let refresh = RefreshService(networkService: network, cacheCoordinator: CacheCoordinator(defaults: UserDefaults(suiteName: suiteName)!))
        refresh.setDataModel(dataModel)
        let probe = HoldingPriceProbe(holdings: symbols.map { makeRealTimeTrade($0) })
        dataModel.realTimeTrades = probe.holdings

        withObservationTracking {
            for holding in probe.holdings { _ = holding.realTimeInfo }
        } onChange: {
            // Called as the first holding changes; the task runs at the pass's next suspension.
            Task { @MainActor in probe.recordPrices() }
        }

        await refresh.performRefreshAllTrades(limitedTo: symbols, force: true)

        XCTAssertEqual(probe.pricesSeenByOtherWork, [100, 101, 102])
        XCTAssertEqual(probe.holdings.map(\.realTimeInfo.currentPrice), [100, 101, 102])
    }

    func testAQuoteServedFromTheScriptsCacheKeepsTheTimeItWasFetched() async throws {
        let suiteName = TestDefaultsSuite.makeName("RefreshFetchTime-")
        defer { TestDefaultsSuite.remove(suiteName) }

        let fetchedAt = (Date().timeIntervalSince1970 - 120).rounded()
        let observed = Int(fetchedAt) - 300
        func quote(_ symbol: String, price: Double, fetchedAt: TimeInterval?) -> StockFetchResult {
            var result = StockFetchResult(currency: "USD", symbol: symbol, shortName: symbol, regularMarketTime: observed,
                                          exchangeTimezoneName: "America/New_York", regularMarketPrice: price,
                                          regularMarketPreviousClose: 99, displayPrice: price)
            result.fetchedAt = fetchedAt
            return result
        }
        let network = FakeQuoteNetwork(results: [
            quote("FETCHCACHED", price: 101, fetchedAt: fetchedAt),
            quote("FETCHUNSTAMPED", price: 102, fetchedAt: nil),
            // A time ahead of the clock is never shown as later than now.
            quote("FETCHFUTURE", price: 103, fetchedAt: Date().timeIntervalSince1970 + 3_600),
        ])
        let refresh = RefreshService(networkService: network, cacheCoordinator: CacheCoordinator(defaults: UserDefaults(suiteName: suiteName)!))
        refresh.setDataModel(dataModel)
        dataModel.realTimeTrades = ["FETCHCACHED", "FETCHUNSTAMPED", "FETCHFUTURE"].map { makeRealTimeTrade($0) }

        let before = Int(Date().timeIntervalSince1970)
        await refresh.performRefreshAllTrades(limitedTo: ["FETCHCACHED", "FETCHUNSTAMPED", "FETCHFUTURE"], force: true)
        let after = Int(Date().timeIntervalSince1970)

        let updated = Dictionary(uniqueKeysWithValues: dataModel.realTimeTrades.map { ($0.trade.name, $0.realTimeInfo.lastUpdateTime) })
        XCTAssertEqual(updated["FETCHCACHED"], Int(fetchedAt), "the price is shown as updated when it was fetched")
        for symbol in ["FETCHUNSTAMPED", "FETCHFUTURE"] {
            let time = try XCTUnwrap(updated[symbol] ?? nil, symbol)
            XCTAssertTrue((before...after).contains(time), symbol)
        }
        // The fetch updates freshness. The bar itself predates the cache entry.
        let manager = dataModel.historicalDataManager
        let samples = manager.allPortfolioMenuPriceSnapshots(for: "FETCHCACHED")
        XCTAssertFalse(samples.isEmpty)
        XCTAssertTrue(samples.allSatisfy { $0.price == 101 && $0.timestamp == Date(timeIntervalSince1970: Double(observed)) })
        XCTAssertEqual(manager.storedPriceSnapshots(for: "FETCHCACHED").map(\.timestamp),
                       [Date(timeIntervalSince1970: Double(observed))])
    }
}

/// The holdings' prices as other main-actor work first sees them during a refresh.
@MainActor
private final class HoldingPriceProbe {
    let holdings: [RealTimeTrade]
    private(set) var pricesSeenByOtherWork: [Double]?

    init(holdings: [RealTimeTrade]) { self.holdings = holdings }

    func recordPrices() {
        if pricesSeenByOtherWork == nil { pricesSeenByOtherWork = holdings.map(\.realTimeInfo.currentPrice) }
    }
}

actor FakeQuoteNetwork: NetworkService {
    private let results: [StockFetchResult]
    private(set) var requestedSymbols: [[String]] = []

    private let onRequest: (@MainActor @Sendable () -> Void)?

    init(results: [StockFetchResult], onRequest: (@MainActor @Sendable () -> Void)? = nil) {
        self.results = results
        self.onRequest = onRequest
    }

    func fetchQuote(for symbol: String) async throws -> StockFetchResult {
        throw NetworkError.noData("not used")
    }

    func fetchBatchQuotes(for symbols: [String]) async throws -> [StockFetchResult] {
        requestedSymbols.append(symbols.map { $0.uppercased() })
        await onRequest?()
        return results.filter { result in symbols.contains { $0.uppercased() == result.symbol } }
    }

    func fetchHistoricalData(for symbol: String, from startDate: Date, to endDate: Date) async throws -> [PriceSnapshot] { [] }

    func verifyAPIKey(service: String) async throws -> Bool { true }
}

extension DataModelTests {
    // Good test: guards the fix for an old quote charted as a new price (2026-12-13).
    func testPartialRefreshRecordsOnlySuccessfulPricesAtTheirObservationTimes() async throws {
        let manager = HistoricalDataManager.shared
        let suite = TestDefaultsSuite.makeName("MixedRefresh")
        defer { TestDefaultsSuite.remove(suite) }
        guard let defaults = InMemoryTestDefaults(suiteName: suite) else { return XCTFail("No defaults") }
        let old = Int(Date().addingTimeInterval(-172800).timeIntervalSince1970)
        let held = FakeTrading212Account.row("OLDER", price: 110, units: "10")
        held.realTimeInfo.lastUpdateTime = old
        held.realTimeInfo.regularMarketTime = old
        held.realTimeInfo.prevClosePrice = 100
        let fresh = FakeTrading212Account.row("FRESH", price: 60, units: "10")
        dataModel.realTimeTrades = [held, fresh]
        let observed = Int(Date().timeIntervalSince1970) - 3600
        let network = FakeQuoteNetwork(results: [
            StockFetchResult(currency: "GBP", symbol: "FRESH", shortName: "Fresh", regularMarketTime: observed,
                             exchangeTimezoneName: "Europe/London", regularMarketPrice: 61,
                             regularMarketPreviousClose: 60, displayPrice: 61)
        ])
        let service = RefreshService(networkService: network, cacheCoordinator: CacheCoordinator(defaults: defaults),
                                     isConnected: { true })
        service.setDataModel(dataModel)
        let started = Date()
        let result = await service.performRefreshAllTrades(limitedTo: ["FRESH", "OLDER"], force: true)
        XCTAssertEqual(result, .completed(updated: 1, cached: 0, failed: 1))
        XCTAssertEqual(manager.storedPriceSnapshots(for: "FRESH").last?.timestamp,
                       Date(timeIntervalSince1970: Double(observed)))
        XCTAssertEqual(held.realTimeInfo.lastUpdateTime, old)
        XCTAssertFalse(manager.storedPriceSnapshots(for: "OLDER").contains { $0.timestamp >= started })
    }
}
