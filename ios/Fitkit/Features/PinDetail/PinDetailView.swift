import SafariServices
import SwiftUI

struct PinDetailView: View {
    @Environment(AppModel.self) private var app
    @Environment(CartModel.self) private var cart
    @Environment(\.dismiss) private var dismiss
    /// Set when shown in an `edgeSheet`, which grows the summary thumbnail
    /// as it's pulled to full screen and slides itself away on Done.
    @Environment(\.edgeSheet) private var edgeSheet
    @State private var model: PinDetailModel
    @State private var browsingURL: IdentifiableURL?
    /// Set while the "Get this look" builder is pushed.
    @State private var lookResult: AnalysisResult?

    /// Removes the pin from the grid; the sheet is dismissed by the caller.
    var onRemove: () -> Void
    /// Set when the view sits in a side panel rather than a sheet. There's no
    /// swipe to dismiss there, so a close button leads the toolbar instead.
    var onClose: (() -> Void)?

    init(pin: Pin, onClose: (() -> Void)? = nil, onRemove: @escaping () -> Void) {
        _model = State(initialValue: PinDetailModel(pin: pin))
        self.onClose = onClose
        self.onRemove = onRemove
    }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(model.pin.displayTitle)
                .navigationBarTitleDisplayMode(.inline)
                // In the side panel a store page pushes in place, keeping the
                // grid beside it. A sheet covers the screen with Safari.
                .navigationDestination(item: browsingURL(inPanel: true)) { item in
                    StoreWebView(url: item.url)
                }
                .navigationDestination(isPresented: isBuildingLook) {
                    if let lookResult {
                        LookBuilderView(pin: model.pin, result: lookResult)
                    }
                }
                .toolbar {
                    if let onClose {
                        ToolbarItem(placement: .topBarLeading) {
                            Button(action: onClose) {
                                Label("Close", systemImage: "xmark")
                            }
                            .keyboardShortcut(.cancelAction)
                            .accessibilityIdentifier("pin.close")
                        }
                    } else {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") {
                                if let edgeSheet { edgeSheet.dismiss() } else { dismiss() }
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button {
                                toggleCart()
                            } label: {
                                Label(isInCart ? "Remove from Cart" : "Add to Cart",
                                      systemImage: isInCart ? "cart.badge.minus" : "cart.badge.plus")
                            }
                            .disabled(app.isUIOffline)
                            if case .loaded = model.state {
                                Button {
                                    model.start(api: app.api, app: app, force: true)
                                } label: {
                                    Label("Search Again", systemImage: "arrow.clockwise")
                                }
                                .disabled(app.isUIOffline)
                            }
                            if let url = URL(string: model.pin.pinterestUrl) {
                                Link(destination: url) {
                                    Label("Open in Pinterest", systemImage: "arrow.up.right.square")
                                }
                            }
                            Divider()
                            Button(role: .destructive, action: onRemove) {
                                Label("Remove from Fitkit", systemImage: "eye.slash")
                            }
                            .disabled(app.isUIOffline)
                        } label: {
                            Label("More", systemImage: "ellipsis.circle")
                        }
                        .accessibilityIdentifier("pin.menu")
                    }
                    // Its own circle beside the menu: the spacer keeps the
                    // toolbar from merging the two into one glass capsule.
                    if let url = app.api.shareURL(for: model.pin) {
                        if #available(iOS 26, *) {
                            ToolbarSpacer(.fixed, placement: .topBarLeading)
                        }
                        ToolbarItem(placement: .topBarLeading) {
                            ShareLink(item: url, preview: SharePreview(model.pin.displayTitle)) {
                                Label("Share", systemImage: "square.and.arrow.up")
                            }
                            .accessibilityIdentifier("pin.share")
                        }
                    }
                }
        }
        .onAppear { model.start(api: app.api, app: app) }
        .onDisappear { model.cancel() }
        .fullScreenCover(item: browsingURL(inPanel: false)) { item in
            SafariView(url: item.url).ignoresSafeArea()
        }
    }

    private var isInCart: Bool { cart.contains(model.pin) }

    /// Cards in the edge sheet are a darker glass than the sheet behind
    /// them, turning solid at full screen. Elsewhere the list keeps its usual
    /// solid cells.
    private var rowBackground: SheetRowBackground? {
        edgeSheet.map { SheetRowBackground(context: $0) }
    }

    private var isBuildingLook: Binding<Bool> {
        Binding { lookResult != nil } set: { if !$0 { lookResult = nil } }
    }

    private func browsingURL(inPanel: Bool) -> Binding<IdentifiableURL?> {
        Binding {
            (onClose != nil) == inPanel ? browsingURL : nil
        } set: {
            browsingURL = $0
        }
    }

    private func toggleCart() {
        Task { await cart.toggle(model.pin, api: app.api, app: app) }
    }

    @ViewBuilder private var content: some View {
        switch model.state {
        case .loading, .analyzing:
            VStack(spacing: 20) {
                PinImage(url: app.api.resolve(model.pin.imageUrl), dominantColor: model.pin.dominantColor)
                    .aspectRatio(model.pin.aspectRatio, contentMode: .fit)
                    .frame(maxHeight: 180)
                    .clipShape(.rect(cornerRadius: 14))
                ProgressView()
                    .controlSize(.large)
                VStack(spacing: 6) {
                    Text("Finding the pieces…")
                        .font(.headline)
                    Text("Spotting each item and searching stores for matches. This can take up to a minute.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)

        case .noItems(let message):
            // Nothing wearable in the picture, so offer to clear it out.
            ContentUnavailableView {
                Label("Nothing to Shop", systemImage: "tshirt")
            } description: {
                Text(message)
            } actions: {
                VStack(spacing: 12) {
                    Button(role: .destructive, action: onRemove) {
                        Label("Remove from Fitkit", systemImage: "eye.slash")
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("pin.remove")
                    Button("Search Again") { model.start(api: app.api, app: app, force: true) }
                }
                .disabled(app.isUIOffline)
            }

        case .offline:
            ContentUnavailableView {
                Label("You're Offline", systemImage: "wifi.slash")
            } description: {
                Text("This pin hasn't been broken down on this device yet. Connect to see its pieces.")
            } actions: {
                Button("Try Again") { model.start(api: app.api, app: app) }
                    .buttonStyle(.borderedProminent)
            }

        case .failed(let message, let canRetry):
            ContentUnavailableView {
                Label("No Results", systemImage: "magnifyingglass")
            } description: {
                Text(message)
            } actions: {
                if canRetry {
                    Button("Try Again") { model.start(api: app.api, app: app, force: true) }
                        .buttonStyle(.borderedProminent)
                        .disabled(app.isUIOffline)
                }
            }

        case .loaded(let result):
            List {
                Section {
                    PinSummaryRow(pin: model.pin, imageURL: app.api.resolve(model.pin.imageUrl),
                                  result: result, sheet: edgeSheet)
                        .listRowBackground(rowBackground)
                }

                // One row per piece: the best match, titled with the piece
                // itself rather than the store's long product name.
                Section("The Pieces") {
                    ForEach(result.items) { item in
                        if let listing = item.listings.first {
                            ListingRow(title: item.label, listing: listing,
                                       imageURL: app.api.resolve(item.cropUrl ?? listing.thumbnailUrl)) {
                                if let url = URL(string: listing.url) { browsingURL = IdentifiableURL(url: url) }
                            }
                            .listRowBackground(rowBackground)
                        } else {
                            UnmatchedItemRow(item: item, cropURL: app.api.resolve(item.cropUrl))
                                .listRowBackground(rowBackground)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .contentMargins(.bottom, 96, for: .scrollContent)
            // In the edge sheet the sheet draws the background: glass at half
            // height, solid at full screen.
            .scrollContentBackground(edgeSheet == nil ? .automatic : .hidden)
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top <= 1
            } action: { _, isAtTop in
                edgeSheet?.isScrolledToTop = isAtTop
            }
            .overlay(alignment: .bottom) { buyOutfitBar(result: result) }
        }
    }

    /// Pushes the "Get this look" builder, which walks pieces, sizes and an
    /// address, then shows `CheckoutPlanView` once a plan comes back.
    ///
    /// The pill sits low, inset about as far from the sides as from the bottom
    /// so it follows the rounded screen corners, over a fade to dark that
    /// keeps it readable above the list.
    private func buyOutfitBar(result: AnalysisResult) -> some View {
        let total = result.outfitTotal
        return Button {
            lookResult = result
        } label: {
            HStack(spacing: 8) {
                Text("Get This Look")
                if let total {
                    Text("·").foregroundStyle(.black.opacity(0.35))
                    Text(total).monospacedDigit()
                }
            }
            .font(.headline)
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity, minHeight: 56)
            .background(.white, in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .disabled(app.isUIOffline)
        .accessibilityIdentifier("pin.buyOutfit")
        .padding(.horizontal, 22)
        .padding(.bottom, 20)
        .padding(.top, 48)
        .background {
            LinearGradient(colors: [.black.opacity(0), .black.opacity(0.55), .black.opacity(0.9)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
        .ignoresSafeArea(edges: .bottom)
    }
}

private struct PinSummaryRow: View {
    let pin: Pin
    let imageURL: URL?
    let result: AnalysisResult
    /// The thumbnail scales from its resting size up to twice that as the
    /// sheet is pulled to full screen. The row reads the expansion itself so
    /// each frame of the pull re-evaluates this row, not the whole list.
    var sheet: EdgeSheetContext?

    var body: some View {
        let scale = 1 + (sheet?.expansion ?? 0)
        HStack(spacing: 14) {
            PinImage(url: imageURL, dominantColor: pin.dominantColor)
                .frame(width: 56 * scale, height: 72 * scale)
                .clipShape(.rect(cornerRadius: 10 * scale))
            VStack(alignment: .leading, spacing: 4) {
                // The pin's title heads the sheet, so the row leads with what
                // the whole outfit costs.
                if let total = result.outfitTotal {
                    Text(total)
                        .font(.title.weight(.bold))
                        .monospacedDigit()
                        .accessibilityLabel("Total \(total)")
                }
                Text(result.items.count == 1 ? "1 item found" : "\(result.items.count) items found")
                    .font(.body)
                    .foregroundStyle(.secondary)
                if result.demo {
                    Label("Demo results", systemImage: "flask")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A piece we spotted but couldn't match to a store.
private struct UnmatchedItemRow: View {
    let item: DetectedItem
    let cropURL: URL?

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let cropURL {
                    PinImage(url: cropURL)
                } else {
                    Image(systemName: item.symbolName)
                        .font(.title3)
                        .foregroundStyle(.tint)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.tint.opacity(0.12))
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(.rect(cornerRadius: 10))

            VStack(alignment: .leading, spacing: 3) {
                Text(item.label)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                Text(item.error ?? "No match in stores yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }
}

struct ListingRow: View {
    /// Shown instead of the store's product name, which tends to be a keyword
    /// salad. The rest of the listing - store, price, link - stays as is.
    let title: String
    let listing: Listing
    let imageURL: URL?
    var onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 12) {
                PinImage(url: imageURL, emptySymbol: "bag")
                    .frame(width: 52, height: 52)
                    .clipShape(.rect(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        Text(listing.merchant)
                        if listing.inStock == false {
                            Text("· Out of stock")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer(minLength: 8)

                if let price = listing.price, !price.isEmpty {
                    Text(price)
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                }
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let url = URL(string: listing.url) {
                Button { onOpen() } label: { Label("Open", systemImage: "safari") }
                ShareLink(item: url)
                Button {
                    UIPasteboard.general.url = url
                } label: {
                    Label("Copy Link", systemImage: "doc.on.doc")
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the store page")
    }
}

struct IdentifiableURL: Identifiable, Hashable {
    let url: URL
    var id: String { url.absoluteString }
}

struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

/// A card in the edge sheet: dark glass at half height, fading to the
/// standard solid grey card as the sheet turns solid at full screen.
private struct SheetRowBackground: View {
    let context: EdgeSheetContext

    var body: some View {
        let solid = context.solidity
        ZStack {
            if solid < 1 {
                if #available(iOS 26.0, *) {
                    Color.clear.glassEffect(.regular.tint(.black.opacity(0.35)), in: .rect)
                } else {
                    Rectangle().fill(.ultraThinMaterial).overlay(.black.opacity(0.25))
                }
            }
            Color(.secondarySystemGroupedBackground).opacity(solid)
        }
    }
}
