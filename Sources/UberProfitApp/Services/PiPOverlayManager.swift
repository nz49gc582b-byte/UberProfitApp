import Foundation
import AVKit
import AVFoundation
import CoreMedia
import CoreVideo
import UIKit

/// Gerencia a janela flutuante de Picture-in-Picture (`AVPictureInPictureController`)
/// com 4 formatos (Auto-Compacto, Faixa Fina, Mini Canto e Clássico), cache leve de `CVPixelBuffer`
/// e exibição de resumo do turno quando sem oferta ativa.
@MainActor
public final class PiPOverlayManager: NSObject, ObservableObject, @preconcurrency AVPictureInPictureControllerDelegate, @preconcurrency AVPictureInPictureSampleBufferPlaybackDelegate {

    @Published public private(set) var isPiPActive: Bool = false
    @Published public private(set) var isPiPPossible: Bool = false
    @Published public private(set) var layoutStyle: PiPLayoutStyle = .autoCompact

    public let displayLayer = AVSampleBufferDisplayLayer()

    private var pipController: AVPictureInPictureController?
    private var refreshTimer: Timer?
    private var currentAnalysis: RideAnalysis?
    private var acceptedConfirmationAnalysis: RideAnalysis?
    private var currentDisplayMode: PrimaryMetricDisplay = .gross
    private var cachedPixelBuffer: CVPixelBuffer?
    private var statusObservation: NSKeyValueObservation?
    private var confirmationExpireDate: Date?
    private var isAutoStartPreferred: Bool = false

    // Resumo do turno atual exibido de forma discreta na barra em espera
    private var shiftRideCount: Int = 0
    private var shiftNetProfitBRL: Double = 0.0
    private var isReaderActive: Bool = false

    public override init() {
        super.init()
        setupDisplayLayer()
        startFrameFeedTimer()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            self?.setupPiPController()
        }
    }

    private func setupDisplayLayer() {
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1.0).cgColor
        rebuildActivePixelBuffer()
        enqueueCachedFrame()
    }

    private func setupPiPController() {
        guard pipController == nil, AVPictureInPictureController.isPictureInPictureSupported() else {
            return
        }

        let contentSource = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )

        let controller = AVPictureInPictureController(contentSource: contentSource)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = isAutoStartPreferred
        controller.requiresLinearPlayback = true

        statusObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
            let possible = ctrl.isPictureInPicturePossible
            Task { @MainActor in
                self?.isPiPPossible = possible
            }
        }

        self.pipController = controller
    }

    public func togglePiP() {
        if pipController == nil {
            setupPiPController()
        }
        guard let pipController else { return }
        if pipController.isPictureInPictureActive {
            pipController.stopPictureInPicture()
        } else {
            enqueueCachedFrame()
            pipController.startPictureInPicture()
        }
    }

    public func setAutoStartEnabled(_ enabled: Bool) {
        isAutoStartPreferred = enabled
        pipController?.canStartPictureInPictureAutomaticallyFromInline = enabled
        if !enabled {
            stopPiPIfActive()
        }
    }

    public func stopPiPIfActive() {
        guard let pipController, pipController.isPictureInPictureActive else { return }
        pipController.stopPictureInPicture()
    }

    /// Altera o formato da janela PiP em tempo real (inclusive com o PiP já aberto)
    public func setLayoutStyle(_ style: PiPLayoutStyle) {
        guard style != layoutStyle else { return }
        layoutStyle = style
        rebuildActivePixelBuffer()
        flushAndPushImmediateFrame()
    }

    /// Atualiza os dados do turno exibidos de forma discreta no PiP em espera (sem piscar oferta ativa)
    public func updateShiftSummary(rideCount: Int, netProfitBRL: Double, readerActive: Bool) {
        let changed = (rideCount != shiftRideCount) ||
                      (abs(netProfitBRL - shiftNetProfitBRL) >= 0.01) ||
                      (readerActive != isReaderActive)
        guard changed else { return }

        shiftRideCount = rideCount
        shiftNetProfitBRL = netProfitBRL
        isReaderActive = readerActive

        // Só redesenha imediatamente se o PiP estiver em modo de espera (sem oferta nem confirmação ativa)
        if currentAnalysis == nil && !isShowingConfirmation {
            rebuildActivePixelBuffer()
            flushAndPushImmediateFrame()
        }
    }

    public func updateCard(with analysis: RideAnalysis?, displayMode: PrimaryMetricDisplay = .gross) {
        // Se uma confirmação de "CORRIDA SALVA NOS GANHOS" está ativa na tela, não deixa um CLEAR_CARD (nil) apagá-la antes dos 4,5s
        if analysis == nil && isShowingConfirmation {
            return
        }
        if analysis != nil {
            confirmationExpireDate = nil
            acceptedConfirmationAnalysis = nil
        }
        self.currentAnalysis = analysis
        self.currentDisplayMode = displayMode
        rebuildActivePixelBuffer()
        flushAndPushImmediateFrame()
    }

    /// Exibe por 4,5 segundos na janela PiP a confirmação verde de que a corrida foi registrada automaticamente nos Ganhos
    public func showAcceptedConfirmation(for analysis: RideAnalysis) {
        self.currentAnalysis = nil
        self.acceptedConfirmationAnalysis = analysis
        self.confirmationExpireDate = Date().addingTimeInterval(4.5)
        rebuildActivePixelBuffer()
        flushAndPushImmediateFrame()

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_500_000_000)
            guard let self else { return }
            if let expire = self.confirmationExpireDate, Date() >= expire.addingTimeInterval(-0.2) {
                self.confirmationExpireDate = nil
                self.acceptedConfirmationAnalysis = nil
                if self.currentAnalysis == nil {
                    self.rebuildActivePixelBuffer()
                    self.flushAndPushImmediateFrame()
                }
            }
        }
    }

    private var isShowingConfirmation: Bool {
        guard let expire = confirmationExpireDate, acceptedConfirmationAnalysis != nil else { return false }
        return Date() < expire
    }

    private func flushAndPushImmediateFrame() {
        displayLayer.flush()
        enqueueCachedFrame()
        enqueueCachedFrame()
        pipController?.invalidatePlaybackState()
    }

    private func startFrameFeedTimer() {
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.enqueueCachedFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// Define o tamanho exato em pixels (sempre par) conforme o formato escolhido e o estado (espera vs oferta)
    private func activeCanvasSize() -> CGSize {
        let hasActiveCard = (currentAnalysis != nil) || isShowingConfirmation
        switch layoutStyle {
        case .autoCompact:
            // Em espera: faixa bem baixa (4,2:1) que quase não ocupa tela; na oferta: expande para leitura instantânea
            return hasActiveCard ? CGSize(width: 760, height: 284) : CGSize(width: 840, height: 200)
        case .slim:
            // Sempre faixa baixa fixa (3,96:1) — nunca muda de altura
            return CGSize(width: 840, height: 212)
        case .miniCorner:
            // Selo estreito (1,29:1) — ideal para encaixar no cantinho vazio do mapa com gesto de pinça
            return CGSize(width: 440, height: 340)
        case .classic:
            // Cartão clássico refinado (2,47:1)
            return CGSize(width: 760, height: 308)
        }
    }

    private func rebuildActivePixelBuffer() {
        let size = activeCanvasSize()
        let image: UIImage
        if let accepted = acceptedConfirmationAnalysis, isShowingConfirmation {
            image = renderAcceptedImage(for: accepted, size: size)
        } else if let analysis = currentAnalysis {
            image = renderOfferImage(analysis: analysis, displayMode: currentDisplayMode, size: size)
        } else {
            image = renderIdleImage(size: size)
        }
        cachedPixelBuffer = createPixelBuffer(from: image)
    }

    private func enqueueCachedFrame() {
        if cachedPixelBuffer == nil {
            rebuildActivePixelBuffer()
        }
        guard let pixelBuffer = cachedPixelBuffer,
              let sampleBuffer = createSampleBuffer(from: pixelBuffer) else { return }

        if displayLayer.status == .failed {
            displayLayer.flush()
        }
        displayLayer.enqueue(sampleBuffer)
    }

    // MARK: - Renderização HUD (scale 1.0 → 4x mais leve e super nítido)

    private func makeImage(size: CGSize, draw: (CGContext, CGRect) -> Void) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { ctx in
            draw(ctx.cgContext, CGRect(origin: .zero, size: size))
        }
    }

    private func drawGradientBackground(in cg: CGContext, rect: CGRect, top: UIColor, bottom: UIColor) {
        let colors = [top.cgColor, bottom.cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
            cg.drawLinearGradient(
                gradient,
                start: CGPoint(x: rect.midX, y: rect.minY),
                end: CGPoint(x: rect.midX, y: rect.maxY),
                options: []
            )
        } else {
            top.setFill()
            cg.fill(rect)
        }
    }

    private func drawRoundedPill(in rect: CGRect, radius: CGFloat, fill: UIColor, border: UIColor? = nil, borderWidth: CGFloat = 0) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: radius)
        fill.setFill()
        path.fill()
        if let border, borderWidth > 0 {
            border.setStroke()
            path.lineWidth = borderWidth
            path.stroke()
        }
    }

    private func drawAppBadge(source: String, origin: CGPoint, height: CGFloat) -> CGFloat {
        let label = (source == "99") ? "99" : (source == "UBER" ? "UBER" : "OUTRO")
        let width: CGFloat = (source == "99") ? height * 1.45 : height * 2.15
        let rect = CGRect(x: origin.x, y: origin.y, width: width, height: height)

        let bg: UIColor = (source == "99") ? UIColor(red: 1.0, green: 0.78, blue: 0.0, alpha: 1.0) : UIColor.black.withAlphaComponent(0.75)
        let fg: UIColor = (source == "99") ? .black : .white
        drawRoundedPill(in: rect, radius: height * 0.28, fill: bg)

        drawFittedText(
            label,
            in: rect.insetBy(dx: 4, dy: 2),
            maxFontSize: height * 0.58,
            minFontSize: 12,
            weight: .black,
            color: fg,
            alignment: .center
        )
        return width
    }

    // MARK: - Tela de Espera (Discreta + Resumo do Turno)

    private func renderIdleImage(size: CGSize) -> UIImage {
        return makeImage(size: size) { cg, rect in
            // Modo noturno discreto: escuro fosco de baixo brilho para não distrair nem chamar atenção no mapa
            drawGradientBackground(
                in: cg,
                rect: rect,
                top: UIColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1.0),
                bottom: UIColor(red: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
            )

            let borderColor = isReaderActive
                ? UIColor(red: 0.10, green: 0.72, blue: 0.44, alpha: 0.45)
                : UIColor.white.withAlphaComponent(0.14)
            let borderPath = UIBezierPath(roundedRect: rect.insetBy(dx: 3, dy: 3), cornerRadius: 18)
            borderColor.setStroke()
            borderPath.lineWidth = 3
            borderPath.stroke()

            let dotColor = isReaderActive
                ? UIColor(red: 0.16, green: 0.84, blue: 0.48, alpha: 1.0)
                : UIColor.systemGray
            let statusLabel = isReaderActive ? "PROFIT • ATIVO" : "PROFIT • PARADO"
            let profitStr = (shiftNetProfitBRL < 0
                ? String(format: "-R$ %.2f", abs(shiftNetProfitBRL))
                : String(format: "R$ %.2f", shiftNetProfitBRL)
            ).replacingOccurrences(of: ".", with: ",")
            let rideWord = "CORR."

            if layoutStyle == .miniCorner {
                // Mini Canto (440 × 340)
                let dotRect = CGRect(x: 28, y: 34, width: 18, height: 18)
                dotColor.setFill()
                UIBezierPath(ovalIn: dotRect).fill()

                drawFittedText(
                    statusLabel,
                    in: CGRect(x: 56, y: 26, width: rect.width - 76, height: 36),
                    maxFontSize: 26,
                    minFontSize: 18,
                    weight: .heavy,
                    color: UIColor.white.withAlphaComponent(0.88),
                    alignment: .left
                )

                if shiftRideCount > 0 {
                    drawFittedText(
                        "\(profitStr) LIVRE",
                        in: CGRect(x: 24, y: 112, width: rect.width - 48, height: 84),
                        maxFontSize: 52,
                        minFontSize: 28,
                        weight: .black,
                        color: UIColor(red: 0.25, green: 0.90, blue: 0.56, alpha: 1.0),
                        alignment: .center
                    )
                    drawRoundedPill(
                        in: CGRect(x: 56, y: 236, width: rect.width - 112, height: 54),
                        radius: 14,
                        fill: UIColor.white.withAlphaComponent(0.08)
                    )
                    drawFittedText(
                        "TURNO • \(shiftRideCount) \(rideWord)",
                        in: CGRect(x: 64, y: 244, width: rect.width - 128, height: 38),
                        maxFontSize: 26,
                        minFontSize: 16,
                        weight: .bold,
                        color: UIColor.white.withAlphaComponent(0.75),
                        alignment: .center
                    )
                } else {
                    drawFittedText(
                        isReaderActive ? "Monitorando ofertas" : "Leitor desligado",
                        in: CGRect(x: 24, y: 138, width: rect.width - 48, height: 60),
                        maxFontSize: 34,
                        minFontSize: 20,
                        weight: .bold,
                        color: UIColor.white.withAlphaComponent(0.72),
                        alignment: .center
                    )
                    drawFittedText(
                        "TURNO • R$ 0,00 LIVRE",
                        in: CGRect(x: 24, y: 244, width: rect.width - 48, height: 40),
                        maxFontSize: 24,
                        minFontSize: 16,
                        weight: .semibold,
                        color: UIColor.white.withAlphaComponent(0.48),
                        alignment: .center
                    )
                }
            } else {
                // Faixa Fina / Auto-Compacto (espera) / Clássico — layout horizontal super limpo
                let padX: CGFloat = 28
                let topY: CGFloat = rect.height * 0.16
                let dotSize: CGFloat = min(rect.height * 0.11, 22)

                let dotRect = CGRect(x: padX, y: topY + 6, width: dotSize, height: dotSize)
                dotColor.setFill()
                UIBezierPath(ovalIn: dotRect).fill()

                drawFittedText(
                    statusLabel,
                    in: CGRect(x: padX + dotSize + 14, y: topY, width: rect.width * 0.50, height: rect.height * 0.24),
                    maxFontSize: rect.height * 0.17,
                    minFontSize: 20,
                    weight: .heavy,
                    color: UIColor.white.withAlphaComponent(0.85),
                    alignment: .left
                )

                if shiftRideCount > 0 {
                    drawRoundedPill(
                        in: CGRect(x: rect.width - 230, y: topY - 4, width: 202, height: rect.height * 0.24),
                        radius: 12,
                        fill: UIColor.white.withAlphaComponent(0.09)
                    )
                    drawFittedText(
                        "TURNO • \(shiftRideCount) \(rideWord)",
                        in: CGRect(x: rect.width - 224, y: topY, width: 190, height: rect.height * 0.20),
                        maxFontSize: rect.height * 0.13,
                        minFontSize: 16,
                        weight: .bold,
                        color: UIColor.white.withAlphaComponent(0.80),
                        alignment: .center
                    )

                    drawFittedText(
                        "TURNO • \(profitStr) LIVRE",
                        in: CGRect(x: padX, y: rect.height * 0.47, width: rect.width - padX * 2, height: rect.height * 0.42),
                        maxFontSize: rect.height * 0.30,
                        minFontSize: 26,
                        weight: .black,
                        color: UIColor(red: 0.25, green: 0.90, blue: 0.56, alpha: 1.0),
                        alignment: .left
                    )
                } else {
                    drawFittedText(
                        isReaderActive ? "Monitorando ofertas em tempo real..." : "Toque em Iniciar leitor no app",
                        in: CGRect(x: padX, y: rect.height * 0.50, width: rect.width - padX * 2, height: rect.height * 0.36),
                        maxFontSize: rect.height * 0.22,
                        minFontSize: 20,
                        weight: .semibold,
                        color: UIColor.white.withAlphaComponent(0.62),
                        alignment: .left
                    )
                }
            }
        }
    }

    // MARK: - Tela de Oferta Ativa (Verde / Amarelo / Vermelho)

    private func renderOfferImage(analysis: RideAnalysis, displayMode: PrimaryMetricDisplay, size: CGSize) -> UIImage {
        return makeImage(size: size) { cg, rect in
            let (topColor, bottomColor): (UIColor, UIColor) = {
                switch analysis.verdict {
                case .approved:
                    return (UIColor(red: 0.05, green: 0.58, blue: 0.27, alpha: 1.0),
                            UIColor(red: 0.02, green: 0.38, blue: 0.18, alpha: 1.0))
                case .warning:
                    return (UIColor(red: 0.84, green: 0.52, blue: 0.02, alpha: 1.0),
                            UIColor(red: 0.60, green: 0.34, blue: 0.01, alpha: 1.0))
                case .rejected:
                    return (UIColor(red: 0.78, green: 0.11, blue: 0.16, alpha: 1.0),
                            UIColor(red: 0.52, green: 0.06, blue: 0.10, alpha: 1.0))
                }
            }()

            drawGradientBackground(in: cg, rect: rect, top: topColor, bottom: bottomColor)

            let shownKm = (displayMode == .net) ? analysis.netPerKm : analysis.grossPerKm
            let shownHour = (displayMode == .net) ? analysis.netPerHour : analysis.grossPerHour
            let kmString = String(format: "R$ %.2f/km", shownKm).replacingOccurrences(of: ".", with: ",")
            let hourString = String(format: "R$ %.0f/h", shownHour)
            let profitStr = String(format: "%.2f", analysis.netProfitBRL).replacingOccurrences(of: ".", with: ",")

            if layoutStyle == .miniCorner {
                // MINI CANTO (440 × 340) — compacto e direto para leitura na quina do mapa
                let pad: CGFloat = 18
                let badgeW = drawAppBadge(source: analysis.offer.appSource, origin: CGPoint(x: pad, y: 18), height: 42)
                drawRoundedPill(
                    in: CGRect(x: pad + badgeW + 10, y: 18, width: rect.width - pad * 2 - badgeW - 10, height: 42),
                    radius: 12,
                    fill: UIColor.black.withAlphaComponent(0.28)
                )
                drawFittedText(
                    analysis.verdict.rawValue,
                    in: CGRect(x: pad + badgeW + 16, y: 22, width: rect.width - pad * 2 - badgeW - 22, height: 34),
                    maxFontSize: 26,
                    minFontSize: 16,
                    weight: .black,
                    color: .white,
                    alignment: .center
                )

                // R$/km gigante no centro
                drawFittedText(
                    kmString,
                    in: CGRect(x: pad, y: 78, width: rect.width - pad * 2, height: 96),
                    maxFontSize: 74,
                    minFontSize: 42,
                    weight: .black,
                    color: .white,
                    alignment: .center
                )

                // Linha secundária: R$/h + Lucro Livre
                drawRoundedPill(
                    in: CGRect(x: pad, y: 188, width: rect.width - pad * 2, height: 64),
                    radius: 14,
                    fill: UIColor.black.withAlphaComponent(0.24)
                )
                drawFittedText(
                    "\(hourString)  •  LUCRO R$ \(profitStr)",
                    in: CGRect(x: pad + 10, y: 198, width: rect.width - pad * 2 - 20, height: 44),
                    maxFontSize: 30,
                    minFontSize: 18,
                    weight: .heavy,
                    color: .white,
                    alignment: .center
                )

                // Rodapé
                let footer = String(
                    format: "Tarifa R$ %.2f • %.1f km • %d min",
                    analysis.offer.fareBRL,
                    analysis.offer.totalDistanceKm,
                    analysis.offer.totalMinutes
                ).replacingOccurrences(of: ".", with: ",")
                drawFittedText(
                    footer,
                    in: CGRect(x: pad, y: 274, width: rect.width - pad * 2, height: 44),
                    maxFontSize: 24,
                    minFontSize: 15,
                    weight: .bold,
                    color: UIColor.white.withAlphaComponent(0.92),
                    alignment: .center
                )
                return
            }

            // FAIXA FINA (840 × 212) | AUTO-COMPACTO EXPANDIDO (760 × 284) | CLÁSSICO (760 × 308)
            let isSlim = rect.height <= 224
            let padX: CGFloat = 20
            let headerH: CGFloat = isSlim ? 44 : 52
            let headerY: CGFloat = isSlim ? 12 : 16

            // Cabeçalho: badge do app + veredito + chip de lucro líquido
            let headerRect = CGRect(x: padX, y: headerY, width: rect.width - padX * 2, height: headerH)
            drawRoundedPill(in: headerRect, radius: 13, fill: UIColor.black.withAlphaComponent(0.26))

            let badgeH = headerH - 12
            let badgeW = drawAppBadge(source: analysis.offer.appSource, origin: CGPoint(x: headerRect.minX + 8, y: headerRect.minY + 6), height: badgeH)

            drawFittedText(
                analysis.verdict.rawValue,
                in: CGRect(x: headerRect.minX + badgeW + 18, y: headerRect.minY + 6, width: headerRect.width * 0.36, height: badgeH),
                maxFontSize: isSlim ? 26 : 30,
                minFontSize: 18,
                weight: .black,
                color: .white,
                alignment: .left
            )

            drawFittedText(
                "LUCRO R$ \(profitStr)",
                in: CGRect(x: headerRect.midX - 20, y: headerRect.minY + 6, width: headerRect.width * 0.50, height: badgeH),
                maxFontSize: isSlim ? 28 : 32,
                minFontSize: 18,
                weight: .heavy,
                color: UIColor.white,
                alignment: .right
            )

            // Métricas gigantes no centro: R$/km à esquerda e R$/h à direita
            let metricsY: CGFloat = headerRect.maxY + (isSlim ? 8 : 18)
            let metricsH: CGFloat = isSlim ? 86 : 122
            let leftW = (rect.width - padX * 2) * 0.56
            let rightW = (rect.width - padX * 2) * 0.42

            drawFittedText(
                kmString,
                in: CGRect(x: padX, y: metricsY, width: leftW, height: metricsH),
                maxFontSize: isSlim ? 68 : 84,
                minFontSize: 38,
                weight: .black,
                color: .white,
                alignment: .left
            )

            drawFittedText(
                hourString,
                in: CGRect(x: rect.width - padX - rightW, y: metricsY, width: rightW, height: metricsH),
                maxFontSize: isSlim ? 68 : 84,
                minFontSize: 38,
                weight: .black,
                color: .white,
                alignment: .right
            )

            // Rodapé informativo limpo
            let footerY = rect.height - (isSlim ? 44 : 58)
            let footerH: CGFloat = isSlim ? 34 : 44
            let footerString = String(
                format: "Tarifa R$ %.2f  •  %.1f km total  •  %d min  •  Comb. -R$ %.2f",
                analysis.offer.fareBRL,
                analysis.offer.totalDistanceKm,
                analysis.offer.totalMinutes,
                analysis.fuelCostBRL
            ).replacingOccurrences(of: ".", with: ",")

            drawFittedText(
                footerString,
                in: CGRect(x: padX, y: footerY, width: rect.width - padX * 2, height: footerH),
                maxFontSize: isSlim ? 24 : 28,
                minFontSize: 16,
                weight: .bold,
                color: UIColor.white.withAlphaComponent(0.92),
                alignment: .center
            )
        }
    }

    // MARK: - Tela de Confirmação Verde (4,5s após aceite automático)

    private func renderAcceptedImage(for analysis: RideAnalysis, size: CGSize) -> UIImage {
        return makeImage(size: size) { cg, rect in
            drawGradientBackground(
                in: cg,
                rect: rect,
                top: UIColor(red: 0.04, green: 0.60, blue: 0.30, alpha: 1.0),
                bottom: UIColor(red: 0.02, green: 0.40, blue: 0.20, alpha: 1.0)
            )

            let isSlim = rect.height <= 224
            let padX: CGFloat = 18
            let headerH: CGFloat = isSlim ? 42 : 52
            let headerRect = CGRect(x: padX, y: isSlim ? 12 : 16, width: rect.width - padX * 2, height: headerH)
            drawRoundedPill(in: headerRect, radius: 13, fill: UIColor.black.withAlphaComponent(0.26))

            drawFittedText(
                "CORRIDA SALVA NOS GANHOS",
                in: headerRect.insetBy(dx: 10, dy: 6),
                maxFontSize: isSlim ? 26 : 30,
                minFontSize: 16,
                weight: .heavy,
                color: .white,
                alignment: .center
            )

            let netStr = (analysis.netProfitBRL >= 0
                ? String(format: "+R$ %.2f LIVRE", analysis.netProfitBRL)
                : String(format: "-R$ %.2f LIVRE", abs(analysis.netProfitBRL))
            ).replacingOccurrences(of: ".", with: ",")
            let centerY = headerRect.maxY + (isSlim ? 10 : 22)
            let centerH = rect.height - centerY - (isSlim ? 48 : 66)

            drawFittedText(
                netStr,
                in: CGRect(x: padX, y: centerY, width: rect.width - padX * 2, height: centerH),
                maxFontSize: layoutStyle == .miniCorner ? 58 : (isSlim ? 64 : 78),
                minFontSize: 32,
                weight: .black,
                color: .white,
                alignment: .center
            )

            let footer = String(
                format: "[%@] Tarifa R$ %.2f • %.1f km • %d min",
                analysis.offer.appSource,
                analysis.offer.fareBRL,
                analysis.offer.totalDistanceKm,
                analysis.offer.totalMinutes
            ).replacingOccurrences(of: ".", with: ",")

            drawFittedText(
                footer,
                in: CGRect(x: padX, y: rect.height - (isSlim ? 44 : 58), width: rect.width - padX * 2, height: isSlim ? 34 : 44),
                maxFontSize: isSlim ? 24 : 28,
                minFontSize: 15,
                weight: .bold,
                color: UIColor.white.withAlphaComponent(0.94),
                alignment: .center
            )
        }
    }

    /// Desenha texto centralizado verticalmente na caixa, reduzindo a fonte automaticamente para nunca cortar números com "..."
    private func drawFittedText(
        _ text: String,
        in rect: CGRect,
        maxFontSize: CGFloat,
        minFontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        alignment: NSTextAlignment
    ) {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = .byTruncatingTail

        var currentSize = maxFontSize
        var chosenFont = UIFont.systemFont(ofSize: currentSize, weight: weight)
        var measured = (text as NSString).size(withAttributes: [.font: chosenFont])

        while currentSize > minFontSize && (measured.width > rect.width || measured.height > rect.height) {
            currentSize -= 2
            chosenFont = UIFont.systemFont(ofSize: currentSize, weight: weight)
            measured = (text as NSString).size(withAttributes: [.font: chosenFont])
        }

        let drawHeight = min(measured.height, rect.height)
        let yOffset = rect.minY + max((rect.height - drawHeight) * 0.5, 0)
        let drawRect = CGRect(x: rect.minX, y: yOffset, width: rect.width, height: drawHeight)

        let attrs: [NSAttributedString.Key: Any] = [
            .font: chosenFont,
            .foregroundColor: color,
            .paragraphStyle: style
        ]
        (text as NSString).draw(in: drawRect, withAttributes: attrs)
    }

    // MARK: - Conversão e Empacotamento de Vídeo com Cache

    private func createPixelBuffer(from image: UIImage) -> CVPixelBuffer? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height

        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32ARGB,
            attrs as CFDictionary,
            &pixelBuffer
        )

        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue
        ) else {
            return nil
        }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func createSampleBuffer(from buffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDescription: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &formatDescription
        )
        guard let formatDesc = formatDescription else { return nil }

        let now = CMTime(seconds: CACurrentMediaTime(), preferredTimescale: 600)
        var timingInfo = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: now,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: formatDesc,
            sampleTiming: &timingInfo,
            sampleBufferOut: &sampleBuffer
        )

        if let sBuffer = sampleBuffer,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sBuffer, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }

        return sampleBuffer
    }

    // MARK: - AVPictureInPictureControllerDelegate & PlaybackDelegate

    public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPiPActive = true
    }

    public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isPiPActive = false
    }

    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    public func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    public func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        return false
    }

    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    public func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}
