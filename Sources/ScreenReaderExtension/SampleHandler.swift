import ReplayKit
import Vision
import Network
import CoreImage
import UIKit

/// Payload compartilhado enviado via UDP local para o App Principal
public struct RideOfferPayload: Codable, Sendable {
    public let appSource: String?
    public let fareBRL: Double
    public let pickupDistanceKm: Double
    public let tripDistanceKm: Double
    public let totalDistanceKm: Double
    public let pickupMinutes: Int
    public let tripMinutes: Int
    public let totalMinutes: Int
    public let rawRecognizedText: String
    public let timestamp: TimeInterval
}

/// Pacote de confirmação de corrida aceita (ou correção pós-zoom do GPS em listas)
public struct AcceptedRideEventPayload: Codable, Sendable {
    public let status: String // "RIDE_ACCEPTED" ou "RIDE_ACCEPTED_CORRECTION"
    public let triggerReason: String
    public let offer: RideOfferPayload
    public let previousOfferTimestamp: TimeInterval?
}

private struct RecognizedLine {
    let text: String
    let midY: CGFloat
    let height: CGFloat
}

/// Candidato rastreado (suporta múltiplas corridas vistas na Lista de Solicitações / Carrossel da 99)
private struct TrackedOfferCandidate {
    var payload: RideOfferPayload
    let hash: Int
    let pickupStreet: String
    let pickupKeywords: [String]
    let destKeywords: [String]
    let firstSeenTime: TimeInterval
    var lastSeenTime: TimeInterval
    var seenFrameCount: Int
}

@objc(SampleHandler)
public final class SampleHandler: RPBroadcastSampleHandler, @unchecked Sendable {

    // MARK: - Configurações de Performance e Limites
    private let normalThrottleInterval: TimeInterval = 0.35
    private let fastPostOfferThrottleInterval: TimeInterval = 0.22
    private let heartbeatInterval: TimeInterval = 1.5
    private let debounceInterval: TimeInterval = 2.2
    private let udpHost: NWEndpoint.Host = "127.0.0.1"
    private let udpPort: NWEndpoint.Port = 9876

    // MARK: - Estado Interno
    private var lastProcessedTime: TimeInterval = 0
    private var lastHeartbeatTime: TimeInterval = 0
    private var recentOfferHashes: [Int: TimeInterval] = [:]
    private var lastValidOfferSeenTime: TimeInterval = 0
    private var lastSnapshotTime: TimeInterval = 0
    private var acceptedHitCount: Int = 0
    private var idleHitCount: Int = 0
    private var didSendClearCard: Bool = true
    private var didSendAcceptedForLastOffer: Bool = true
    private var isProcessingFrame: Bool = false

    // Pool de candidatos recentes (permite saber QUAL corrida da Lista de Solicitações foi aceita)
    private var candidatePool: [TrackedOfferCandidate] = []
    private var activeOfferPayload: RideOfferPayload?
    private var activeOfferHash: Int = 0

    // Verificação pós-aceite (corrige caso uma corrida da lista tenha sido registrada antes da placa da rua aparecer no GPS)
    private var lastAcceptedCandidateHash: Int = 0
    private var lastAcceptedTimestamp: TimeInterval = 0
    private var lastAcceptedOfferTimestamp: TimeInterval = 0

    // Controle de "Corrida Encaixada" (quando o motorista JÁ está em uma corrida e toca outra perto do destino)
    private var isDriverCurrentlyOnTrip: Bool = false
    private var wasInActiveTripWhenOfferArrived: Bool = false
    private var didFinishPreviousTripAfterOffer: Bool = false
    private var finishedPreviousTripTime: TimeInterval = 0
    private var preOfferScreenSnapshot: String = ""
    private var lastAcceptedHitTime: TimeInterval = 0
    private var foreignFrameCount: Int = 0
    private var preOfferPanelLines: [String] = []
    private var sawAmbiguousChange: Bool = false
    private var novelPanelStreak: Int = 0
    private var lastAccurateRetryTime: TimeInterval = 0
    private var lastUnreadSnapshotTime: TimeInterval = 0

    /// Nível de "restos de card de oferta" ainda visíveis na tela:
    /// `.hard` = certeza de que ainda é card/lista/aviso (bloqueia qualquer registro);
    /// `.soft` = textos que também podem existir na tela da corrida aceita (só frases fortes de embarque registram);
    /// `.none` = tela limpa de card.
    private enum CardRemnantLevel {
        case none, soft, hard
    }

    private var udpConnection: NWConnection?
    private let processingQueue = DispatchQueue(label: "com.uberprofit.screenreader.vision", qos: .userInteractive)

    // MARK: - Regex Pré-Compiladas (Uber Driver + 99 Motorista)
    private static let priceRegex = try! NSRegularExpression(
        pattern: #"(?<!\+)(?:R\s*\$|RS|R5|\$)\s*(\d{1,3}(?:[.,]\s*\d{2}))(?!\s*/)"#,
        options: [.caseInsensitive]
    )
    private static let acceptButtonPriceRegex = try! NSRegularExpression(
        pattern: #"Aceitar\s+por\s+(?:R\s*\$|RS|R5|\$)\s*(\d{1,3}(?:[.,]\s*\d{2}))"#,
        options: [.caseInsensitive]
    )
    // Formato Uber e 99 Pop tradicional: "3 min (0.8 km)" ou "8 min (3,2 km)"
    private static let stepOutsideParenRegex = try! NSRegularExpression(
        pattern: #"(?:(\d{1,2})\s*h(?:oras?)?\s*)?(\d{1,3})\s*min(?:utos?)?\s*[\(\[\{]\s*(\d{1,3}(?:[.,]\d{1,2})?)\s*(km|m)\s*[\)\]\}]"#,
        options: [.caseInsensitive]
    )
    // Formato 99 Lista de Solicitações / Radar: "(3 min 1 km)" ou "(7 min 2,8 km)" (tolera colchetes/separador do OCR)
    private static let stepInsideParenRegex = try! NSRegularExpression(
        pattern: #"[\(\[\{]\s*(?:(\d{1,2})\s*h(?:oras?)?\s*)?(\d{1,3})\s*min(?:utos?)?\s*[,·•\-]?\s*(\d{1,3}(?:[.,]\d{1,2})?)\s*(km|m)\s*[\)\]\}]"#,
        options: [.caseInsensitive]
    )
    // Fallback tolerante quando o OCR omite o fechamento de parêntese (ex.: "6 min 1,1 km" ou "3 min [1,2 km]")
    // Não inclui •/·/- de propósito para nunca somar a linha de resumo da Uber com os passos individuais!
    private static let stepLooseRegex = try! NSRegularExpression(
        pattern: #"(?:(\d{1,2})\s*h(?:oras?)?\s*)?(\d{1,3})\s*min(?:utos?)?\s*(?:\x28|\[|\s)\s*(\d{1,3}(?:[.,]\d{1,2})?)\s*(km|m)\b"#,
        options: [.caseInsensitive]
    )
    // Linha de resumo da Uber ou barra de navegação pós-aceite: "15 min • 5.4 km"
    private static let uberSummaryRegex = try! NSRegularExpression(
        pattern: #"(?:(\d{1,2})\s*h(?:oras?)?\s*)?(\d{1,3})\s*min(?:utos?)?\s*[•·\-]\s*(\d{1,3}(?:[.,]\d{1,2})?)\s*(km|m)\b"#,
        options: [.caseInsensitive]
    )
    // Número "99" isolado (marca do app), sem colar em outros dígitos/vírgulas: evita confundir "R$ 19,99" ou "Av. 2399" com a 99
    private static let standalone99Regex = try! NSRegularExpression(
        pattern: #"(?<![\d.,])99(?![\d.,])"#,
        options: []
    )
    // Multiplicadores de mapa ocioso da 99: "1,1 ~ 1,6x" ou "1,1X-1,6X"
    private static let idleSurgeBadgeRegex = try! NSRegularExpression(
        pattern: #"\d[.,]\d\s*(?:x\s*)?[~\-]\s*\d[.,]\d\s*x"#,
        options: [.caseInsensitive]
    )
    // Marcador exclusivo de card de oferta/lista da 99: "42 corridas", "+999 corridas", "114 corridas"
    private static let passengerRidesCountRegex = try! NSRegularExpression(
        pattern: #"\+?\d{1,4}\s+corridas\b"#,
        options: [.caseInsensitive]
    )
    // Marcador exclusivo de card de oferta: "R$ 1,25/km" ou "R$2,37/km" (captura o número para fallback quando o 2º passo fica coberto!)
    private static let cardRatePerKmRegex = try! NSRegularExpression(
        pattern: #"(?:R\s*\$|RS|\$)\s*(\d{1,2}[.,]\d{2})\s*/\s*km"#,
        options: [.caseInsensitive]
    )

    // MARK: - Ciclo de Vida do ReplayKit
    public override func broadcastStarted(withSetupInfo setupInfo: [String : NSObject]?) {
        processingQueue.async { [weak self] in
            self?.setupUDPConnectionOnQueue()
        }
        sendPingStatus(status: "BROADCAST_STARTED")
    }

    public override func broadcastPaused() {
        sendPingStatus(status: "BROADCAST_PAUSED")
    }

    public override func broadcastResumed() {
        processingQueue.async { [weak self] in
            self?.setupUDPConnectionOnQueue()
        }
        sendPingStatus(status: "BROADCAST_RESUMED")
    }

    public override func broadcastFinished() {
        sendPingStatus(status: "BROADCAST_FINISHED")
        processingQueue.async { [weak self] in
            self?.udpConnection?.cancel()
            self?.udpConnection = nil
        }
    }

    public override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        let now = CACurrentMediaTime()

        if (now - lastHeartbeatTime) >= heartbeatInterval {
            lastHeartbeatTime = now
            sendPingStatus(status: "BROADCAST_ACTIVE")
        }

        let wallNow = Date().timeIntervalSince1970
        let pendingTimeout: TimeInterval = pendingWindowSeconds()
        let isPendingAcceptCheck = !didSendAcceptedForLastOffer && lastValidOfferSeenTime > 0 && ((wallNow - lastValidOfferSeenTime) <= pendingTimeout)
        let activeThrottle = isPendingAcceptCheck ? fastPostOfferThrottleInterval : normalThrottleInterval

        guard (now - lastProcessedTime) >= activeThrottle, !isProcessingFrame else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        lastProcessedTime = now
        isProcessingFrame = true

        let orientationRaw = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? UInt32
        let cgOrientation = CGImagePropertyOrientation(rawValue: orientationRaw ?? CGImagePropertyOrientation.up.rawValue) ?? .up

        autoreleasepool {
            defer { isProcessingFrame = false }
            performFastOCR(on: pixelBuffer, orientation: cgOrientation, timestamp: wallNow)
        }
    }

    // MARK: - OCR de Baixa Latência com Suporte a Lista de Corridas e Anti-"Outro Motorista"
    private func performFastOCR(
        on pixelBuffer: CVPixelBuffer,
        orientation: CGImagePropertyOrientation,
        timestamp: TimeInterval,
        level: VNRequestTextRecognitionLevel = .fast,
        isRetry: Bool = false
    ) {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = level
        request.recognitionLanguages = ["pt-BR", "en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.010
        request.regionOfInterest = CGRect(x: 0.0, y: 0.0, width: 1.0, height: 0.95)

        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: orientation, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return
        }

        guard let observations = request.results, !observations.isEmpty else {
            checkAndClearStaleCard(now: timestamp)
            return
        }

        let sortedObservations = observations.sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        let cleanScreenLines: [String] = sortedObservations
            .compactMap { $0.topCandidates(1).first?.string }
            .map { $0.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !isSelfOverlayLine($0) }

        let allScreenText = cleanScreenLines.joined(separator: "\n")
        let normalizedAll = Self.stripDiacritics(allScreenText.uppercased())

        // BLOQUEIO SE O MOTORISTA ESTIVER DENTRO DO PRÓPRIO APP UBERPROFIT OU EM TELAS DE HISTÓRICO
        if isInsideOwnAppOrHistoryScreen(allScreenText) {
            checkAndClearStaleCard(now: timestamp)
            return
        }

        // TRAVA IMEDIATA: Se apareceu "Esta corrida foi aceita por outro motorista" ou indisponível/expirada!
        if isOfferTakenByAnotherDriverOrUnavailable(normalizedAll) {
            acceptedHitCount = 0
            if !isSolicitacoesListScreen(normalizedAll) {
                // Card único modal: limpa o pool por completo para não sobrar resíduo
                candidatePool.removeAll()
            } else if let activeHash = activeOfferPayload.map({ computeOfferHash(fare: $0.fareBRL, totalKm: $0.totalDistanceKm, totalMin: $0.totalMinutes) }) {
                candidatePool.removeAll { $0.hash == activeHash }
            }
            // Só avisa UMA vez (antes repetia a cada quadro enquanto o aviso estava na tela)
            if candidatePool.isEmpty && !didSendAcceptedForLastOffer {
                didSendAcceptedForLastOffer = true
                didSendClearCard = true
                sendPingStatus(status: "RIDE_DECLINED")
            }
            return
        }

        // TRAVA DE CANCELAMENTO: Se o passageiro ou motorista cancelou a corrida, volta imediatamente ao estado livre!
        if isTripCancelledScreen(normalizedAll) {
            acceptedHitCount = 0
            idleHitCount = 0
            isDriverCurrentlyOnTrip = false
            wasInActiveTripWhenOfferArrived = false
            didFinishPreviousTripAfterOffer = false
            finishedPreviousTripTime = 0
            preOfferScreenSnapshot = ""
            preOfferPanelLines = []
            if !didSendAcceptedForLastOffer {
                candidatePool.removeAll()
                didSendAcceptedForLastOffer = true
                didSendClearCard = true
                sendPingStatus(status: "RIDE_DECLINED")
            }
            return
        }

        // Filtra linhas dos 82% inferiores da tela (suporta tanto card único quanto Lista de Solicitações)
        var cardLines: [RecognizedLine] = []
        for obs in sortedObservations {
            guard obs.boundingBox.midY <= 0.82,
                  let candidate = obs.topCandidates(1).first else { continue }
            let clean = candidate.string.replacingOccurrences(of: "\u{00A0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !isSelfOverlayLine(clean) else { continue }

            cardLines.append(
                RecognizedLine(
                    text: clean,
                    midY: obs.boundingBox.midY,
                    height: obs.boundingBox.height
                )
            )
        }

        // Extrai TODOS os cards válidos visíveis na tela (1 card no modo normal, ou 2-3 cards no modo Lista da 99)
        let parsedCards = parseAllRideCardsOnScreen(from: cardLines, allScreenText: allScreenText, timestamp: timestamp)

        // A tela PARECE uma oferta (preço + km/min + botão Aceitar/Negocia) mas a leitura rápida não montou o card:
        // refaz UMA vez com o OCR preciso (corrige parênteses/vírgulas lidos errado) e, se ainda falhar, grava a tela no Console.
        if parsedCards.isEmpty && looksLikeOfferScreen(normalizedAll) {
            if !isRetry && (timestamp - lastAccurateRetryTime) >= 0.9 {
                lastAccurateRetryTime = timestamp
                performFastOCR(on: pixelBuffer, orientation: orientation, timestamp: timestamp, level: .accurate, isRetry: true)
                return
            }
            if isRetry && (timestamp - lastUnreadSnapshotTime) >= 3.0 {
                lastUnreadSnapshotTime = timestamp
                let flat = normalizedAll.replacingOccurrences(of: "\n", with: " | ")
                sendTextStatus(status: "SCREEN_SNAPSHOT", text: "[OFERTA NAO LIDA] " + String(flat.prefix(420)))
            }
        }

        guard !parsedCards.isEmpty else {
            // Se já aceitou uma corrida nos últimos 12s a partir de uma lista, confere se a placa da rua no GPS confirma outro card da lista
            verifyRecentListAcceptAgainstGPSScreen(normalizedUpper: normalizedAll, now: timestamp)

            checkIfOfferWasAcceptedOnScreen(
                allScreenText: allScreenText,
                cleanLines: cleanScreenLines,
                cardLines: cardLines,
                now: timestamp
            )
            checkAndClearStaleCard(now: timestamp)
            return
        }

        // Limpa candidatos antigos (> 35s) do pool
        candidatePool.removeAll { (timestamp - $0.lastSeenTime) > 35.0 }

        let hasTopNavWhileCardOpen =
            normalizedAll.contains("PROXIMA CORRIDA") ||
            normalizedAll.contains("PROXIMA VIAGEM") ||
            normalizedAll.contains("VIAGEM ATUAL") ||
            normalizedAll.contains("CORRIDA ATUAL") ||
            normalizedAll.contains("VIRE A DIREITA") ||
            normalizedAll.contains("VIRE A ESQUERDA") ||
            normalizedAll.contains("SIGA EM FRENTE") ||
            normalizedAll.contains("SIGA PELA")

        let isNewOfferSession = didSendAcceptedForLastOffer || (lastValidOfferSeenTime > 0 && (timestamp - lastValidOfferSeenTime) > 5.0)
        if isNewOfferSession {
            // Se a Corrida 1 já tinha sido finalizada e abriu uma oferta nova sem barra de navegação ativa, estamos LIVRES!
            if didFinishPreviousTripAfterOffer && !hasTopNavWhileCardOpen {
                isDriverCurrentlyOnTrip = false
                preOfferScreenSnapshot = ""
                preOfferPanelLines = []
            }
            // Nova oferta começando: limpa candidatos antigos e define com precisão se já estamos em corrida
            candidatePool.removeAll()
            wasInActiveTripWhenOfferArrived = isDriverCurrentlyOnTrip || hasTopNavWhileCardOpen
            novelPanelStreak = 0
            sawAmbiguousChange = false
            didFinishPreviousTripAfterOffer = false
            finishedPreviousTripTime = 0
        }

        // Atualiza o pool de candidatos com cada card visível na tela (sem misturar dados entre cards!)
        var primaryCandidate: TrackedOfferCandidate? = nil

        for card in parsedCards {
            let hash = computeOfferHash(fare: card.payload.fareBRL, totalKm: card.payload.totalDistanceKm, totalMin: card.payload.totalMinutes)
            if let idx = candidatePool.firstIndex(where: { $0.hash == hash }) {
                var existing = candidatePool[idx]
                existing.lastSeenTime = timestamp
                existing.seenFrameCount += 1
                // Preserva o timestamp original para manter o mesmo ID
                existing.payload = RideOfferPayload(
                    appSource: card.payload.appSource,
                    fareBRL: card.payload.fareBRL,
                    pickupDistanceKm: card.payload.pickupDistanceKm,
                    tripDistanceKm: card.payload.tripDistanceKm,
                    totalDistanceKm: card.payload.totalDistanceKm,
                    pickupMinutes: card.payload.pickupMinutes,
                    tripMinutes: card.payload.tripMinutes,
                    totalMinutes: card.payload.totalMinutes,
                    rawRecognizedText: card.payload.rawRecognizedText,
                    timestamp: existing.payload.timestamp
                )
                candidatePool[idx] = existing
                if primaryCandidate == nil { primaryCandidate = existing }
            } else {
                let newEntry = TrackedOfferCandidate(
                    payload: card.payload,
                    hash: hash,
                    pickupStreet: card.pickupStreet,
                    pickupKeywords: card.pickupKeywords,
                    destKeywords: card.destKeywords,
                    firstSeenTime: timestamp,
                    lastSeenTime: timestamp,
                    seenFrameCount: 1
                )
                candidatePool.append(newEntry)
                if primaryCandidate == nil { primaryCandidate = newEntry }
            }
        }

        guard let chosenPrimary = primaryCandidate else { return }

        activeOfferPayload = chosenPrimary.payload
        activeOfferHash = chosenPrimary.hash
        lastValidOfferSeenTime = timestamp
        didSendClearCard = false
        didSendAcceptedForLastOffer = false
        acceptedHitCount = 0
        idleHitCount = 0
        foreignFrameCount = 0

        pruneExpiredHashes(now: timestamp)

        // Envia cada card novo visível na lista (ou reenvia o principal a cada 2.2s para manter o PiP atualizado)
        for card in parsedCards {
            let hash = computeOfferHash(fare: card.payload.fareBRL, totalKm: card.payload.totalDistanceKm, totalMin: card.payload.totalMinutes)
            if let poolItem = candidatePool.first(where: { $0.hash == hash }) {
                if let lastSeen = recentOfferHashes[hash], (timestamp - lastSeen) < debounceInterval {
                    continue
                }
                recentOfferHashes[hash] = timestamp
                sendOfferViaUDP(poolItem.payload)
            }
        }
    }

    // MARK: - Fatiamento Espacial de Cards (Suporta Card Único e Lista Vertical de Solicitações da 99)
    private struct ParsedCardBlock {
        let payload: RideOfferPayload
        let pickupStreet: String
        let pickupKeywords: [String]
        let destKeywords: [String]
    }

    private func parseAllRideCardsOnScreen(
        from lines: [RecognizedLine],
        allScreenText: String,
        timestamp: TimeInterval
    ) -> [ParsedCardBlock] {
        let lowerAll = allScreenText.lowercased()
        let is99Screen = containsStandalone99(lowerAll) ||
                         lowerAll.contains("solicitações") ||
                         lowerAll.contains("solicitacoes") ||
                         lowerAll.contains("buscando") ||
                         lowerAll.contains("pgto") ||
                         lowerAll.contains("tarifa base") ||
                         lowerAll.contains("cpf verif") ||
                         lowerAll.contains("perfil premium") ||
                         lowerAll.contains("perfil essencial") ||
                         lowerAll.contains("pop nova") ||
                         lowerAll.contains("corridas") ||
                         lowerAll.contains("negocia") ||
                         lowerAll.contains("poupa")

        // 1. Tenta fatiar a tela em blocos iniciados por cada linha de preço principal (ideal para a Lista da 99)
        var fareLineIndices: [(index: Int, fare: Double)] = []
        for (i, line) in lines.enumerated() {
            if let fare = extractFareFromSingleLine(line) {
                // Evita duplicar se duas linhas muito próximas (< 0.03 de midY) tiverem o mesmo valor
                if let last = fareLineIndices.last,
                   abs(lines[last.index].midY - line.midY) < 0.035,
                   abs(last.fare - fare) < 0.05 {
                    continue
                }
                fareLineIndices.append((index: i, fare: fare))
            }
        }

        var results: [ParsedCardBlock] = []

        let isSingleNegociaCard = lowerAll.contains("aceitar por r$") || lowerAll.contains("aceitar por rs")
        if fareLineIndices.count >= 2 && !isSingleNegociaCard {
            // MODO LISTA (2 ou mais preços de corridas empilhados na tela):
            // Cada bloco vai da linha do preço atual até a linha anterior ao próximo preço!
            for k in 0..<fareLineIndices.count {
                let startIdx = fareLineIndices[k].index
                let endIdx = (k + 1 < fareLineIndices.count) ? (fareLineIndices[k + 1].index - 1) : (lines.count - 1)
                guard startIdx <= endIdx else { continue }
                let slice = Array(lines[startIdx...endIdx])
                let cardTimestamp = timestamp + Double(k) * 0.12
                if let block = buildCardBlock(from: slice, explicitFare: fareLineIndices[k].fare, force99: is99Screen, timestamp: cardTimestamp) {
                    results.append(block)
                }
            }
            if !results.isEmpty {
                return results
            }
        }

        // 2. Fallback: Card Único na tela
        if let singleFare = extractMainFareBRL(from: lines),
           let block = buildCardBlock(from: lines, explicitFare: singleFare, force99: is99Screen, timestamp: timestamp) {
            return [block]
        }

        return []
    }

    private func containsStandalone99(_ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return Self.standalone99Regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private func extractFareFromSingleLine(_ line: RecognizedLine) -> Double? {
        let lower = line.text.lowercased()
        if lower.contains("incluíd") ||
           lower.contains("incluid") ||
           lower.contains("inclus") ||
           lower.contains("incl.") ||
           lower.contains("taxa de parada") ||
           lower.contains("corrida longa") ||
           lower.contains("bônus") ||
           lower.contains("bonus") ||
           lower.contains("adicional") ||
           lower.contains("tarifa base") ||
           lower.contains("dinâmica") ||
           lower.contains("dinamica") ||
           lower.contains("prioritária") ||
           lower.contains("prioritaria") ||
           lower.contains("est. de") ||
           lower.contains("aceitar por") ||
           lower.contains("/km") ||
           lower.contains("/h") ||
           lower.contains("lucro") ||
           lower.contains("comb") {
            return nil
        }

        let nsRange = NSRange(line.text.startIndex..<line.text.endIndex, in: line.text)
        let matches = Self.priceRegex.matches(in: line.text, options: [], range: nsRange)
        // Ignora a fileira de botões de contraproposta do rodapé da 99 Negocia (que tem 2 ou 3 preços na mesma linha)
        if matches.count > 1 { return nil }

        guard let match = matches.first,
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: line.text) else { return nil }
        let rawValue = line.text[range]
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ",", with: ".")
        guard let value = Double(rawValue), value >= 4.5, value <= 950.0 else { return nil }
        return value
    }

    private func buildCardBlock(
        from sliceLines: [RecognizedLine],
        explicitFare: Double,
        force99: Bool,
        timestamp: TimeInterval
    ) -> ParsedCardBlock? {
        let sliceText = sliceLines.map(\.text).joined(separator: "\n")
        let lowerSlice = sliceText.lowercased()
        let is99 = force99 || containsStandalone99(lowerSlice) || lowerSlice.contains("negocia") || lowerSlice.contains("pop nova") || lowerSlice.contains("corridas")
        let appSource = is99 ? "99" : "UBER"

        var (pickupKm, tripKm, totalKm, pickupMin, tripMin, totalMin, stepCount) = extractStructuredSteps(from: sliceText)

        // Na 99, cada card individual normalmente tem 2 passos (embarque + destino).
        // Porém, se o 2º passo estiver coberto (ex.: pelo PiP ou borda da tela — como na Foto 3),
        // podemos recuperar a distância total exata pela taxa "R$ X,XX/km" impressa no topo do card da 99!
        if is99 && stepCount < 2 {
            let nsRange = NSRange(sliceText.startIndex..<sliceText.endIndex, in: sliceText)
            if let rateMatch = Self.cardRatePerKmRegex.firstMatch(in: sliceText, options: [], range: nsRange),
               rateMatch.numberOfRanges > 1,
               let rRange = Range(rateMatch.range(at: 1), in: sliceText),
               let ratePerKm = Double(sliceText[rRange].replacingOccurrences(of: ",", with: ".")),
               ratePerKm >= 0.40, ratePerKm <= 25.0 {
                let inferredTotal = explicitFare / ratePerKm
                let knownPickupKm = (stepCount == 1) ? totalKm : 0.0
                let knownPickupMin = (stepCount == 1) ? totalMin : 0
                if inferredTotal >= max(knownPickupKm + 0.15, 0.5) && inferredTotal <= 80.0 {
                    pickupKm = knownPickupKm
                    tripKm = max(inferredTotal - knownPickupKm, 0.2)
                    totalKm = inferredTotal
                    pickupMin = knownPickupMin
                    tripMin = max(Int((tripKm * 2.4).rounded()), 2)
                    totalMin = pickupMin + tripMin
                    stepCount = 2
                }
            }
            if stepCount < 2 {
                return nil
            }
        }
        guard totalKm >= 0.4, totalMin >= 1 else {
            return nil
        }

        let (pickupStreet, pickupKw, destKw) = extractAddressTokens(from: sliceLines)

        let payload = RideOfferPayload(
            appSource: appSource,
            fareBRL: explicitFare,
            pickupDistanceKm: pickupKm,
            tripDistanceKm: tripKm,
            totalDistanceKm: totalKm,
            pickupMinutes: pickupMin,
            tripMinutes: tripMin,
            totalMinutes: totalMin,
            rawRecognizedText: sliceText,
            timestamp: timestamp
        )

        return ParsedCardBlock(
            payload: payload,
            pickupStreet: pickupStreet,
            pickupKeywords: pickupKw,
            destKeywords: destKw
        )
    }

    // MARK: - Motor de Detecção de Corrida Aceita (v4)
    //
    // Regras fundamentais (validadas contra prints reais da 99 e Uber):
    //  1. Telas de "Solicitações" / Lista da 99 ("Escolha uma", "Km até o embarque", "Fazer nova oferta",
    //     "Ainda buscando", "Mapa de Chamadas", "Solicitaçõe...") NUNCA podem registrar corrida.
    //  2. Telas de fim de corrida ("Finalizar corrida", "Deslize para finalizar", "Avalie o passageiro",
    //     "Receber dinheiro") NUNCA podem registrar corrida — apenas sinalizam que a Corrida 1 terminou.
    //  3. Corrida encaixada (toca enquanto você já está na Corrida 1):
    //     • Enquanto a Corrida 1 ainda rola: fica guardada por até 6 minutos. Só registra na hora se
    //       aparecer confirmação explícita de fila ("Próxima corrida", "Corrida na fila", "Corrida aceita")
    //       ou a rua de embarque da Corrida 2 (que não existia na Corrida 1). Botões da Corrida 1 jamais disparam.
    //     • Ao finalizar a Corrida 1: abre janela de 25s. Se voltar para "Buscando" → recusada (zero falso aceite).
    //       Se pular direto para o embarque da Corrida 2 → registra automaticamente.
    //       Se ficar em dúvida depois dos 25s → pergunta por notificação silenciosa com 1 toque.

    private func pendingWindowSeconds() -> TimeInterval {
        if !wasInActiveTripWhenOfferArrived { return 35.0 }
        if didFinishPreviousTripAfterOffer && finishedPreviousTripTime > 0 {
            return max((finishedPreviousTripTime - lastValidOfferSeenTime) + 45.0, 45.0)
        }
        return 360.0
    }

    private static func wordTokens(_ normalized: String) -> [String] {
        normalized.components(separatedBy: CharacterSet.letters.inverted).filter { $0.count >= 3 }
    }

    private func panelLines(from lines: [RecognizedLine]) -> [String] {
        var result: [String] = []
        for line in lines where line.midY < 0.45 && line.height >= 0.016 {
            let norm = Self.stripDiacritics(line.text.uppercased())
            let words = Self.wordTokens(norm)
            if words.joined().count >= 6 {
                result.append(words.joined(separator: " "))
            }
        }
        return result
    }

    /// Encerra uma oferta pendente que passou da janela.
    /// Só pergunta ao motorista se a Corrida 1 acabou de ser finalizada e a tela ficou ambígua (nem "Buscando", nem embarque claro).
    private func settleExpiredOffer() {
        let freshest = candidatePool.map { $0.lastSeenTime }.max() ?? 0
        let session = candidatePool.filter { freshest - $0.lastSeenTime <= 6.0 }
        let target = session.max(by: { $0.lastSeenTime < $1.lastSeenTime })
        let shouldAsk = wasInActiveTripWhenOfferArrived && didFinishPreviousTripAfterOffer && sawAmbiguousChange

        acceptedHitCount = 0
        idleHitCount = 0
        novelPanelStreak = 0
        sawAmbiguousChange = false
        didFinishPreviousTripAfterOffer = false
        finishedPreviousTripTime = 0
        candidatePool.removeAll()
        didSendAcceptedForLastOffer = true

        if shouldAsk, let target = target {
            sendMaybeAcceptedViaUDP(target.payload, reason: "Corrida encaixada após finalizar a anterior (sem confirmação clara)")
        } else {
            sendPingStatus(status: "RIDE_UNKNOWN")
        }
    }

    private func checkIfOfferWasAcceptedOnScreen(
        allScreenText: String,
        cleanLines: [String],
        cardLines: [RecognizedLine],
        now: TimeInterval
    ) {
        let upper = allScreenText.uppercased()
        let normalizedUpper = Self.stripDiacritics(upper)
        let isIdle = isIdleRadarScreen(upper: upper, normalizedUpper: normalizedUpper, cleanLines: cleanLines)
        let isListUI = isSolicitacoesListScreen(normalizedUpper)
        let isDropoff = isDropoffOrFinishingScreen(normalizedUpper)
        let remnants = classifyOfferCardRemnants(upper: upper, normalizedUpper: normalizedUpper, cardLines: cardLines)

        // A. Sem oferta pendente: aprende continuamente se o motorista está livre ou em corrida ativa
        if didSendAcceptedForLastOffer || candidatePool.isEmpty || lastValidOfferSeenTime <= 0 {
            if isIdle {
                isDriverCurrentlyOnTrip = false
                preOfferScreenSnapshot = ""
                preOfferPanelLines = []
            } else if isListUI || remnants == .hard {
                // Tela de Solicitações / Lista / Card nunca marca o motorista como "em corrida"
                return
            } else if !isOtherNonDriverApp(normalizedUpper) &&
                        (isDropoff ||
                         hasStrongTripOnlyIndicators(normalizedUpper) ||
                         (hasDriverContext(normalizedUpper) && hasActiveTripOrNavigationIndicators(normalizedUpper))) {
                isDriverCurrentlyOnTrip = true
                preOfferScreenSnapshot = normalizedUpper
                preOfferPanelLines = panelLines(from: cardLines)
            }
            return
        }

        let elapsed = now - lastValidOfferSeenTime
        guard elapsed >= 0.35 else { return }

        // Tela de desembarque / finalização / pagamento / avaliação da Corrida 1:
        // Roda ANTES do timeout para não expirar enquanto o passageiro está pagando ou descendo do carro!
        // E jamais pode disparar aceite.
        if isDropoff {
            acceptedHitCount = 0
            novelPanelStreak = 0
            if wasInActiveTripWhenOfferArrived {
                didFinishPreviousTripAfterOffer = true
                finishedPreviousTripTime = now
                preOfferScreenSnapshot = ""
                preOfferPanelLines = []
            }
            return
        }

        if elapsed > pendingWindowSeconds() {
            settleExpiredOffer()
            return
        }

        // Corridas vistas na MESMA "sessão de visualização" (até 6s antes do último quadro com card na tela).
        let freshestSeen = candidatePool.map { $0.lastSeenTime }.max() ?? now
        let sessionPoolForDecision = candidatePool.filter { freshestSeen - $0.lastSeenTime <= 6.0 }

        let isStillOnPreviousTrip = wasInActiveTripWhenOfferArrived && !didFinishPreviousTripAfterOffer

        // Snapshot de diagnóstico (a cada 2,0s nos primeiros 35s, ou nos 25s pós-finalização da Corrida 1)
        let inPostDropoffLogWindow = didFinishPreviousTripAfterOffer && finishedPreviousTripTime > 0 && (now - finishedPreviousTripTime) <= 25.0
        if (elapsed <= 35.0 || inPostDropoffLogWindow) && (now - lastSnapshotTime) >= 2.0 {
            lastSnapshotTime = now
            let modeTag = wasInActiveTripWhenOfferArrived
                ? (didFinishPreviousTripAfterOffer ? "[POS-CORRIDA1]" : "[ENCAIXADA]")
                : (sessionPoolForDecision.count > 1 ? "[LISTA:\(sessionPoolForDecision.count)]" : "[LIVRE]")
            let flat = upper.replacingOccurrences(of: "\n", with: " | ")
            sendTextStatus(status: "SCREEN_SNAPSHOT", text: "\(modeTag) " + String(flat.prefix(360)))
        }

        // 1. Motorista saiu para outro app (WhatsApp, Instagram, Waze, Google Maps, YouTube, Tela de Início...):
        //    • Quando é CERTEZA de outro app (`otherApp == true`) no modo livre → encerra em 2 quadros (~0,5s).
        //    • Quando NÃO é outro app (`otherApp == false`) → NÃO mata a oferta em 1,7s! A tela de embarque da 99
        //      frequentemente anima o mapa por 2-4s ou fica com o endereço oculto sem imprimir "99" nem "Corrida".
        let otherApp = isOtherNonDriverApp(normalizedUpper)
        let tripUIContext = hasDriverContext(normalizedUpper) || hasMapOrTripUIContext(normalizedUpper)
        if otherApp {
            foreignFrameCount += 1
            acceptedHitCount = 0
            let limit = wasInActiveTripWhenOfferArrived ? Int.max : 2
            if foreignFrameCount >= limit {
                foreignFrameCount = 0
                idleHitCount = 0
                novelPanelStreak = 0
                sawAmbiguousChange = false
                candidatePool.removeAll()
                didSendAcceptedForLastOffer = true
                didSendClearCard = true
                sendPingStatus(status: "RIDE_DECLINED")
            }
            return
        }
        foreignFrameCount = 0

        // 2. "Aceita por outro motorista" / indisponível
        if isOfferTakenByAnotherDriverOrUnavailable(normalizedUpper) {
            acceptedHitCount = 0
            return
        }

        let nsRangeAll = NSRange(upper.startIndex..<upper.endIndex, in: upper)
        let hasPriceOnScreen = extractMainFareBRL(from: cardLines) != nil
        let hasListStepsOnScreen = Self.stepInsideParenRegex.firstMatch(in: upper, options: [], range: nsRangeAll) != nil

        // 4. Tela ociosa (radar "Buscando", "Ainda buscando solicitações", "Mapa de Chamadas", "Você está online"):
        //    A oferta foi recusada ou expirou → encerra imediatamente e volta o motorista para livre.
        if isIdle && !hasPriceOnScreen && !hasListStepsOnScreen {
            acceptedHitCount = 0
            idleHitCount += 1
            if idleHitCount >= 2 && elapsed >= 1.5 {
                idleHitCount = 0
                isDriverCurrentlyOnTrip = false
                wasInActiveTripWhenOfferArrived = false
                didFinishPreviousTripAfterOffer = false
                finishedPreviousTripTime = 0
                preOfferScreenSnapshot = ""
                preOfferPanelLines = []
                novelPanelStreak = 0
                sawAmbiguousChange = false
                candidatePool.removeAll()
                didSendAcceptedForLastOffer = true
                didSendClearCard = true
                sendPingStatus(status: "RIDE_DECLINED")
            }
            return
        }

        // 5. Ainda está dentro da tela de Solicitações / Lista da 99 ("Escolha uma", "Km até o embarque",
        //    "Fazer nova oferta", "1 nova(s) corrida(s)", "Solicitaçõe...") ou ainda há restos HARD de card:
        //    BLOQUEIA 100% qualquer aceite!
        if isListUI || remnants == .hard {
            acceptedHitCount = 0
            return
        }

        // 6. Sinais de aceite
        let baseline = preOfferScreenSnapshot
        let hasBaseline = !baseline.isEmpty
        let driverContext = tripUIContext

        var matchedReason: String? = nil
        var confidenceWeight: Int = 0

        if isStillOnPreviousTrip {
            // MODO ENCAIXADA — CORRIDA 1 AINDA EM ANDAMENTO:
            // Só registra imediatamente com confirmação EXPLÍCITA de fila/próxima corrida ou a rua de embarque
            // da Corrida 2 aparecendo pela primeira vez. Botões da Corrida 1 (Cheguei, Navegar, Cancelar...) são ignorados.
            let stackedQueuePhrases: [(pattern: String, label: String)] = [
                ("CORRIDA ACEITA", "Corrida encaixada aceita"),
                ("VIAGEM ACEITA", "Viagem encaixada aceita"),
                ("PROXIMA CORRIDA", "Próxima corrida na fila"),
                ("PROXIMA VIAGEM", "Próxima viagem na fila"),
                ("ADICIONADA A FILA", "Corrida adicionada à fila"),
                ("CORRIDA NA FILA", "Corrida na fila"),
                ("EM FILA", "Corrida na fila"),
                ("A SEGUIR:", "Próxima corrida a seguir")
            ]

            for item in stackedQueuePhrases where normalizedUpper.contains(item.pattern) {
                if hasBaseline && baseline.contains(item.pattern) { continue }
                matchedReason = item.label
                confidenceWeight = 2
                break
            }

            if matchedReason == nil && remnants == .none && elapsed >= 1.2 {
                for candidate in sessionPoolForDecision where candidate.pickupStreet.count >= 6 || candidate.pickupKeywords.count >= 2 {
                    let wasAlreadyInRide1 = hasBaseline && pickupMatches(candidate, in: baseline)
                    if !wasAlreadyInRide1 && pickupMatches(candidate, in: normalizedUpper) {
                        matchedReason = "Embarque da encaixada (\(candidate.pickupStreet))"
                        confidenceWeight = 1
                        break
                    }
                }
            }
        } else {
            // MODO LIVRE — ou logo APÓS FINALIZAR A CORRIDA 1 (se a 99/Uber abriu direto o embarque da Corrida 2):
            // Após finalizar a Corrida 1, aguarda 1,2s para não confundir 1 quadro de transição antes de "Buscando".
            let postDropoffElapsed = (didFinishPreviousTripAfterOffer && finishedPreviousTripTime > 0)
                ? (now - finishedPreviousTripTime)
                : elapsed
            if didFinishPreviousTripAfterOffer && postDropoffElapsed < 1.2 {
                return
            }

            // Frases exclusivas de embarque/corrida iniciada (removidos "ATE O EMBARQUE" e "DESLIZE PARA" genéricos!)
            let pickupStrongPhrases: [(pattern: String, label: String)] = [
                ("CORRIDA ACEITA", "Corrida aceita"),
                ("VIAGEM ACEITA", "Viagem aceita"),
                ("INICIAR VIAGEM", "Iniciar viagem"),
                ("INICIAR CORRIDA", "Iniciar corrida"),
                ("INICIAR UBER", "Iniciar Uber"),
                ("DESLIZE APOS CHEGAR", "Deslize após chegar (99)"),
                ("DESLIZE AO CHEGAR", "Deslize ao chegar (99)"),
                ("DESLIZE QUANDO CHEGAR", "Deslize quando chegar"),
                ("DESLIZE PARA INICIAR", "Deslize para iniciar"),
                ("DESLIZE PARA EMBARCAR", "Deslize para embarcar"),
                ("DESLIZE PARA CHEGAR", "Deslize para chegar"),
                ("DESLIZE PARA BUSCAR", "Deslize para buscar"),
                ("IR PARA O EMBARQUE", "Ir para o embarque"),
                ("IR ATE O EMBARQUE", "Ir até o embarque"),
                ("IR ATE O PASSAGEIRO", "Ir até o passageiro"),
                ("A CAMINHO DO EMBARQUE", "A caminho do embarque"),
                ("LOCAL DE EMBARQUE", "Local de embarque"),
                ("LOCAL DO EMBARQUE", "Local do embarque"),
                ("PONTO DE EMBARQUE", "Ponto de embarque"),
                ("EMBARQUE DE ", "Embarque de passageiro"),
                ("EMBARCAR PASSAGEIRO", "Embarcar passageiro"),
                ("A CAMINHO D", "A caminho do passageiro"),
                ("CHEGUEI AO LOCAL", "Cheguei ao local"),
                ("CHEGUEI NO LOCAL", "Cheguei no local"),
                ("CHEGUEI", "Botão Cheguei"),
                ("VOCE CHEGOU", "Você chegou"),
                ("AGUARDANDO PASSAGEIRO", "Aguardando passageiro"),
                ("TEMPO DE ESPERA", "Tempo de espera no embarque"),
                ("ESPERA GRATUITA", "Espera gratuita no embarque"),
                ("CODIGO DE SEGURANCA", "Código de segurança (PIN)"),
                ("PIN DE SEGURANCA", "PIN de segurança"),
                ("BUSCAR PASSAGEIRO", "Buscar passageiro"),
                ("BUSCANDO PASSAGEIRO", "Buscando passageiro"),
                ("PEGAR PASSAGEIRO", "Pegar passageiro"),
                ("INDO BUSCAR", "Indo buscar"),
                ("INDO ATE", "Indo até passageiro"),
                ("ENCONTRAR COM", "Encontrar com passageiro"),
                ("ENCONTRO COM", "Encontro com passageiro"),
                ("FALAR COM PASSAGEIRO", "Falar com passageiro"),
                ("NOTIFICAR PASSAGEIRO", "Notificar passageiro"),
                ("LIGAR PARA PASSAGEIRO", "Ligar para passageiro"),
                ("CONECTANDO AO PASSAGEIRO", "Conectando ao passageiro"),
                ("INICIAR NAVEGACAO", "Iniciar navegação"),
                ("CANCELAR VIAGEM", "Cancelar viagem"),
                ("CANCELAR CORRIDA", "Cancelar corrida")
            ]

            // Como `otherApp` (WhatsApp/Instagram/Waze) e `isDropoff` já foram barrados acima,
            // no modo livre "CHEGUEI" sem `driverContext` ainda vale 1 ponto (exige 2 quadros seguidos) em vez de ser ignorado!
            let twoFramePatterns: Set<String> = [
                "CHEGUEI", "VOCE CHEGOU", "ENCONTRAR COM", "ENCONTRO COM", "INDO ATE", "INDO BUSCAR"
            ]

            for item in pickupStrongPhrases where normalizedUpper.contains(item.pattern) {
                let needsTwoFrames = twoFramePatterns.contains(item.pattern) && !driverContext
                matchedReason = item.label
                confidenceWeight = needsTwoFrames ? 1 : 2
                break
            }

            // Sinais de navegação ativa (somente com tela 100% limpa de card e contexto de app de corrida)
            if matchedReason == nil && remnants == .none && driverContext {
                let navPhrases: [(pattern: String, label: String)] = [
                    ("A CAMINHO", "A caminho"),
                    ("NAVEGAR", "Botão Navegar ativo"),
                    ("CHEGADA ", "Barra de chegada (ETA)"),
                    ("CHEGADA:", "Barra de chegada (ETA)"),
                    ("CHEGADA AS", "Chegada às"),
                    ("CHEGADA EM", "Chegada em"),
                    ("VIRE A DIREITA", "Navegação: Vire à direita"),
                    ("VIRE A ESQUERDA", "Navegação: Vire à esquerda"),
                    ("SIGA EM FRENTE", "Navegação: Siga em frente"),
                    ("SIGA PELA", "Navegação: Siga pela via"),
                    ("SIGA NA ", "Navegação: Siga na via"),
                    ("MANTENHA-SE A", "Navegação: Mantenha-se"),
                    ("PEGUE A SAIDA", "Navegação: Pegue a saída"),
                    ("NA ROTATORIA", "Navegação: Rotatória"),
                    ("RECENTRALIZAR", "Mapa em navegação"),
                    ("KM/H", "Velocímetro de navegação")
                ]
                for item in navPhrases where normalizedUpper.contains(item.pattern) {
                    matchedReason = item.label
                    confidenceWeight = 1
                    break
                }
            }

            // SINAL C: endereço de embarque da oferta presente na tela de navegação, sem preço R$
            if matchedReason == nil && remnants == .none && elapsed >= 0.8 {
                for candidate in sessionPoolForDecision where pickupMatches(candidate, in: normalizedUpper) {
                    matchedReason = "Rota p/ endereço de embarque (\(candidate.pickupStreet))"
                    confidenceWeight = 1
                    break
                }
            }

            // SINAL D: barra única de tempo/distância até o embarque, sem preço R$ (exige 2 quadros seguidos; outros apps já barrados acima)
            if matchedReason == nil && remnants == .none && elapsed >= 0.8, let pendingOffer = activeOfferPayload {
                let (_, _, totalKm, _, _, totalMin, stepCount) = extractStructuredSteps(from: allScreenText)
                if stepCount == 1 && totalKm > 0 && totalMin > 0 && totalMin <= max(pendingOffer.pickupMinutes + 6, 15) {
                    matchedReason = "Barra de deslocamento até embarque (\(totalMin) min)"
                    confidenceWeight = 1
                }
            }

            // Se finalizou a Corrida 1 e está numa tela do app que NÃO é ociosa (mas ainda não bateu nenhum sinal),
            // marca como ambíguo para poder perguntar ao motorista se estourar os 25s
            if matchedReason == nil && didFinishPreviousTripAfterOffer && driverContext {
                sawAmbiguousChange = true
            }
        }

        guard let reason = matchedReason else { return }

        idleHitCount = 0
        if (now - lastAcceptedHitTime) > 2.5 {
            acceptedHitCount = 0
        }
        lastAcceptedHitTime = now
        if confidenceWeight >= 2 && elapsed >= 0.75 {
            acceptedHitCount += 2
        } else {
            acceptedHitCount += 1
        }

        guard acceptedHitCount >= 2 else { return }

        let (bestCandidate, matchDetail, hasDirectScreenMatch) = selectBestMatchingCandidate(
            from: sessionPoolForDecision,
            normalizedScreen: normalizedUpper,
            rawScreen: allScreenText,
            now: now
        )

        if sessionPoolForDecision.count >= 2 && !hasDirectScreenMatch && elapsed < 3.2 {
            return
        }

        guard let winner = bestCandidate ?? activeOfferPayload.map({
            TrackedOfferCandidate(payload: $0, hash: activeOfferHash, pickupStreet: "", pickupKeywords: [], destKeywords: [], firstSeenTime: now, lastSeenTime: now, seenFrameCount: 1)
        }) else { return }

        acceptedHitCount = 0
        novelPanelStreak = 0
        sawAmbiguousChange = false
        didFinishPreviousTripAfterOffer = false
        finishedPreviousTripTime = 0
        wasInActiveTripWhenOfferArrived = false
        isDriverCurrentlyOnTrip = true
        preOfferScreenSnapshot = normalizedUpper
        preOfferPanelLines = panelLines(from: cardLines)
        didSendAcceptedForLastOffer = true
        didSendClearCard = true

        lastAcceptedCandidateHash = winner.hash
        lastAcceptedTimestamp = now
        lastAcceptedOfferTimestamp = winner.payload.timestamp

        let fullReason = matchDetail.isEmpty ? reason : "\(reason) • \(matchDetail)"
        sendAcceptedOfferViaUDP(winner.payload, reason: fullReason)
    }

    /// Escolhe qual corrida do pool (lista de solicitações) foi realmente aceita cruzando rua de embarque, tempo/km de busca,
    /// tempo de atenção e recência (a última corrida vista antes do card sumir)
    private func selectBestMatchingCandidate(
        from pool: [TrackedOfferCandidate],
        normalizedScreen: String,
        rawScreen: String,
        now: TimeInterval
    ) -> (candidate: TrackedOfferCandidate?, detail: String, hasDirectMatch: Bool) {
        guard !pool.isEmpty else { return (nil, "", false) }
        if pool.count == 1 {
            return (pool[0], "", true)
        }

        let (_, _, navKm, _, _, navMin, stepCount) = extractStructuredSteps(from: rawScreen)
        let freshest = pool.map { $0.lastSeenTime }.max() ?? now

        var bestScore: Int = Int.min
        var bestCandidate: TrackedOfferCandidate = pool[0]
        var bestDetail: String = ""
        var anyDirectMatch = false

        for candidate in pool {
            var score = 0
            var matchedTags: [String] = []

            // 1. Rua / endereço de embarque presente na tela de navegação (tolera "Av." vs "Avenida")
            let coreStreet = Self.stripStreetTypePrefix(candidate.pickupStreet)
            if candidate.pickupStreet.count >= 6 && (normalizedScreen.contains(candidate.pickupStreet) || (coreStreet.count >= 6 && normalizedScreen.contains(coreStreet))) {
                score += 120
                matchedTags.append("rua \(candidate.pickupStreet)")
                anyDirectMatch = true
            } else {
                var kwHits = 0
                for kw in candidate.pickupKeywords where normalizedScreen.contains(kw) {
                    kwHits += 1
                }
                if kwHits >= 2 {
                    score += kwHits * 45
                    matchedTags.append("endereço")
                    anyDirectMatch = true
                } else if kwHits == 1 {
                    score += 20
                }
            }

            // 2. Palavras-chave do destino
            var destHits = 0
            for kw in candidate.destKeywords where normalizedScreen.contains(kw) {
                destHits += 1
            }
            if destHits > 0 {
                score += destHits * 25
                anyDirectMatch = true
            }

            // 3. Tempo e distância de busca na barra de navegação
            if stepCount >= 1 && navMin > 0 {
                let minDiff = abs(navMin - candidate.payload.pickupMinutes)
                let kmDiff = abs(navKm - candidate.payload.pickupDistanceKm)
                if minDiff <= 1 && kmDiff <= 0.4 {
                    score += 70
                    matchedTags.append("\(navMin) min")
                    anyDirectMatch = true
                } else if minDiff <= 2 && kmDiff <= 0.8 {
                    score += 35
                    anyDirectMatch = true
                }
            }

            // 4. Recência: a corrida vista por último antes do card/lista sumir é a que foi tocada
            let gap = freshest - candidate.lastSeenTime
            if gap <= 0.6 {
                score += 60
            } else if gap <= 2.0 {
                score += 20
            }

            // 5. Tempo de atenção: corrida olhada por >= 1,5s ganha bônus; "relâmpago" (< 0,9s) é quase certamente um card
            //    novo que entrou na lista no instante do clique e sofre penalidade
            let observedFor = candidate.lastSeenTime - candidate.firstSeenTime
            if observedFor >= 1.5 {
                score += 40
            } else if observedFor < 0.9 {
                score -= 50
            }

            if score > bestScore {
                bestScore = score
                bestCandidate = candidate
                bestDetail = matchedTags.joined(separator: " + ")
            }
        }

        return (bestCandidate, bestDetail, anyDirectMatch)
    }

    /// Remove prefixos genéricos ("AVENIDA ", "AV. ", "RUA ", "R. ", "TRAVESSA ", etc.) para que
    /// "Avenida Chico Mendes" no card bata com "Av. Chico Mendes" na barra de GPS da 99/Uber!
    private static func stripStreetTypePrefix(_ normalizedStreet: String) -> String {
        let prefixes = ["AVENIDA ", "AV. ", "AV ", "RUA ", "R. ", "TRAVESSA ", "TV. ", "PASSAGEM ", "RODOVIA ", "ROD. ", "ESTRADA ", "ALAMEDA ", "PRACA "]
        for p in prefixes where normalizedStreet.hasPrefix(p) {
            let trimmed = String(normalizedStreet.dropFirst(p.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 5 { return trimmed }
        }
        return normalizedStreet
    }

    /// A tela atual cita o endereço de embarque desta corrida? (rua completa, núcleo sem Av./Rua, ou >= 2 palavras-chave)
    private func pickupMatches(_ candidate: TrackedOfferCandidate, in normalizedScreen: String) -> Bool {
        if candidate.pickupStreet.count >= 6 {
            if normalizedScreen.contains(candidate.pickupStreet) { return true }
            let core = Self.stripStreetTypePrefix(candidate.pickupStreet)
            if core.count >= 6 && normalizedScreen.contains(core) { return true }
        }
        let hits = candidate.pickupKeywords.filter { normalizedScreen.contains($0) }.count
        return hits >= 2
    }

    /// Nos primeiros 12s após aceitar uma corrida de uma Lista (2+ candidatos), confere a rua no GPS UMA vez.
    /// Se o GPS confirmar OUTRA corrida da mesma lista, envia a correção automática (só uma vez, sem vai-e-volta).
    private func verifyRecentListAcceptAgainstGPSScreen(normalizedUpper: String, now: TimeInterval) {
        guard didSendAcceptedForLastOffer,
              lastAcceptedTimestamp > 0,
              (now - lastAcceptedTimestamp) <= 12.0 else { return }

        let freshest = candidatePool.map { $0.lastSeenTime }.max() ?? now
        let session = candidatePool.filter { freshest - $0.lastSeenTime <= 6.0 }
        guard session.count >= 2 else { return }

        // Se a rua da corrida JÁ registrada aparece no GPS, está confirmada: encerra a verificação
        if let current = session.first(where: { $0.hash == lastAcceptedCandidateHash }),
           pickupMatches(current, in: normalizedUpper) {
            lastAcceptedTimestamp = 0
            return
        }

        for candidate in session where candidate.hash != lastAcceptedCandidateHash {
            if pickupMatches(candidate, in: normalizedUpper) {
                let previousTs = lastAcceptedOfferTimestamp
                lastAcceptedCandidateHash = candidate.hash
                lastAcceptedOfferTimestamp = candidate.payload.timestamp
                lastAcceptedTimestamp = 0 // correção única
                sendAcceptedCorrectionViaUDP(
                    candidate.payload,
                    previousTimestamp: previousTs,
                    reason: "Confirmada pela rua no GPS (\(candidate.pickupStreet))"
                )
                break
            }
        }
    }

    // MARK: - Travas de Segurança contra Falso Aceite

    /// Detecta avisos da 99/Uber quando outro motorista aceita a corrida ou quando a oferta expira
    private func isOfferTakenByAnotherDriverOrUnavailable(_ normalizedUpper: String) -> Bool {
        return normalizedUpper.contains("OUTRO MOTORISTA") ||
               normalizedUpper.contains("FOI ACEITA POR") ||
               normalizedUpper.contains("JA FOI ACEITA") ||
               normalizedUpper.contains("NAO ESTA MAIS DISPONIVEL") ||
               normalizedUpper.contains("CORRIDA INDISPONIVEL") ||
               normalizedUpper.contains("VIAGEM INDISPONIVEL") ||
               normalizedUpper.contains("OFERTA EXPIRADA") ||
               normalizedUpper.contains("CORRIDA EXPIRADA") ||
               normalizedUpper.contains("TEMPO ESGOTADO")
    }

    /// Classifica o que ainda restou de card de oferta / lista de Solicitações na tela.
    private func classifyOfferCardRemnants(
        upper: String,
        normalizedUpper: String,
        cardLines: [RecognizedLine]
    ) -> CardRemnantLevel {
        // ---- HARD: certeza de que ainda é card, lista ou aviso de oferta ----
        // Preço de oferta visível
        if extractMainFareBRL(from: cardLines) != nil {
            return .hard
        }

        if normalizedUpper.contains("ACEITAR POR R$") ||
           normalizedUpper.contains("SOLICITACO") ||
           normalizedUpper.contains("ESCOLHA UMA") ||
           normalizedUpper.contains("KM ATE O EMBARQUE") ||
           normalizedUpper.contains("FAZER NOVA OFERTA") ||
           normalizedUpper.contains("ISSO E TUDO POR ENQUANTO") ||
           normalizedUpper.contains("NOVA(S) CORRIDA(S)") ||
           normalizedUpper.contains("MAIS >") {
            return .hard
        }

        let nsRange = NSRange(upper.startIndex..<upper.endIndex, in: upper)

        // Formato entre parênteses da Lista/Radar da 99: "(7 min 2,8 km)"
        if Self.stepInsideParenRegex.firstMatch(in: upper, options: [], range: nsRange) != nil {
            return .hard
        }

        // ---- SOFT: textos de card que TAMBÉM podem aparecer na tela da corrida aceita ----
        if normalizedUpper.contains("POP NOVA") ||
           normalizedUpper.contains("PERFIL ESSENCIAL") ||
           normalizedUpper.contains("PERFIL PREMIUM") ||
           normalizedUpper.contains("CPF VERIF") ||
           normalizedUpper.contains("CPF E CARTAO") ||
           normalizedUpper.contains("ESPERA LONGA") ||
           normalizedUpper.contains("TARIFA BASE") ||
           normalizedUpper.contains("TAXA DE PARADA") ||
           normalizedUpper.contains("PGTO. NO APP") ||
           normalizedUpper.contains("NAO AFETA A TA") {
            return .soft
        }

        // Contador de corridas do passageiro no card: "42 corridas", "+999 corridas"
        if Self.passengerRidesCountRegex.firstMatch(in: upper, options: [], range: nsRange) != nil {
            return .soft
        }

        // Taxa R$/km impressa no card de oferta: "R$ 1,25/km"
        if Self.cardRatePerKmRegex.firstMatch(in: upper, options: [], range: nsRange) != nil {
            return .soft
        }

        return .none
    }

    /// Detecta a tela de Lista de Solicitações da 99 (mesmo quando o PiP cobre parte da palavra "Solicitações").
    private func isSolicitacoesListScreen(_ normalizedUpper: String) -> Bool {
        return normalizedUpper.contains("ESCOLHA UMA") ||
               normalizedUpper.contains("KM ATE O EMBARQUE") ||
               normalizedUpper.contains("AINDA BUSCANDO") ||
               normalizedUpper.contains("MAPA DE CHAMADAS") ||
               normalizedUpper.contains("ISSO E TUDO POR ENQUANTO") ||
               normalizedUpper.contains("FAZER NOVA OFERTA") ||
               normalizedUpper.contains("NOVA(S) CORRIDA(S)") ||
               normalizedUpper.contains("SOLICITACO")
    }

    /// Detecta telas de desembarque / finalização / pagamento / avaliação da corrida atual.
    /// Jamais podem ser confundidas com aceite de uma nova corrida!
    private func isDropoffOrFinishingScreen(_ normalizedUpper: String) -> Bool {
        return normalizedUpper.contains("FINALIZAR CORRIDA") ||
               normalizedUpper.contains("FINALIZAR VIAGEM") ||
               normalizedUpper.contains("DESLIZE PARA FINALIZAR") ||
               normalizedUpper.contains("DESLIZE PARA ENCERRAR") ||
               normalizedUpper.contains("DESLIZE PARA CONCLUIR") ||
               normalizedUpper.contains("CONCLUIR VIAGEM") ||
               normalizedUpper.contains("CONCLUIR CORRIDA") ||
               normalizedUpper.contains("ENCERRAR CORRIDA") ||
               normalizedUpper.contains("ENCERRAR VIAGEM") ||
               normalizedUpper.contains("CHEGUEI AO DESTINO") ||
               normalizedUpper.contains("CHEGOU AO DESTINO") ||
               normalizedUpper.contains("DESEMBARQUE") ||
               normalizedUpper.contains("RECEBER DINHEIRO") ||
               normalizedUpper.contains("VALOR A COBRAR") ||
               normalizedUpper.contains("CONFIRMAR PAGAMENTO") ||
               normalizedUpper.contains("AVALIE O PASSAGEIRO") ||
               normalizedUpper.contains("AVALIAR PASSAGEIRO") ||
               normalizedUpper.contains("COMO FOI A VIAGEM") ||
               normalizedUpper.contains("COMO FOI A CORRIDA") ||
               normalizedUpper.contains("RESUMO DA CORRIDA") ||
               normalizedUpper.contains("RESUMO DA VIAGEM")
    }

    /// Detecta avisos de corrida cancelada pelo passageiro ou pelo motorista
    private func isTripCancelledScreen(_ normalizedUpper: String) -> Bool {
        return normalizedUpper.contains("CORRIDA CANCELADA") ||
               normalizedUpper.contains("VIAGEM CANCELADA") ||
               normalizedUpper.contains("PASSAGEIRO CANCELOU") ||
               normalizedUpper.contains("FOI CANCELADA") ||
               normalizedUpper.contains("CANCELADA PELO PASSAGEIRO") ||
               normalizedUpper.contains("CANCELADA PELO MOTORISTA")
    }

    /// Sinais exclusivos de corrida em andamento na 99/Uber (nunca aparecem no Waze/Google Maps)
    private func hasStrongTripOnlyIndicators(_ normalizedUpper: String) -> Bool {
        return normalizedUpper.contains("INICIAR CORRIDA") ||
               normalizedUpper.contains("INICIAR VIAGEM") ||
               normalizedUpper.contains("DESLIZE APOS CHEGAR") ||
               normalizedUpper.contains("DESLIZE AO CHEGAR") ||
               normalizedUpper.contains("A CAMINHO D") ||
               normalizedUpper.contains("EMBARQUE DE ") ||
               normalizedUpper.contains("CANCELAR CORRIDA") ||
               normalizedUpper.contains("CANCELAR VIAGEM") ||
               normalizedUpper.contains("FINALIZAR CORRIDA") ||
               normalizedUpper.contains("FINALIZAR VIAGEM") ||
               normalizedUpper.contains("AGUARDANDO PASSAGEIRO") ||
               normalizedUpper.contains("DESLIZE PARA FINALIZAR") ||
               normalizedUpper.contains("DESLIZE PARA INICIAR")
    }

    /// Indícios FORTES de que o motorista está em uma corrida em andamento (usado para detectar "corrida encaixada").
    /// Sinais genéricos de mapa (km/h, navegar, chegada...) ficaram de fora de propósito: aparecem também com o motorista livre.
    private func hasActiveTripOrNavigationIndicators(_ normalizedUpper: String) -> Bool {
        return hasStrongTripOnlyIndicators(normalizedUpper) ||
               normalizedUpper.contains("CHEGUEI") ||
               normalizedUpper.contains("DESLIZE PARA") ||
               normalizedUpper.contains("ENCONTRO COM") ||
               normalizedUpper.contains("VIRE A DIREITA") ||
               normalizedUpper.contains("VIRE A ESQUERDA") ||
               normalizedUpper.contains("SIGA EM FRENTE") ||
               normalizedUpper.contains("SIGA PELA")
    }

    private func isIdleRadarScreen(upper: String, normalizedUpper: String, cleanLines: [String]) -> Bool {
        if normalizedUpper.contains("VOCE ESTA ONLINE") ||
           normalizedUpper.contains("PROCURANDO VIAGENS") ||
           normalizedUpper.contains("PROCURANDO CORRIDAS") ||
           normalizedUpper.contains("BUSCANDO VIAGENS") ||
           normalizedUpper.contains("BUSCANDO CORRIDAS") ||
           normalizedUpper.contains("PROCURANDO SOLICITA") ||
           normalizedUpper.contains("AINDA BUSCANDO") ||
           normalizedUpper.contains("MAPA DE CHAMADAS") ||
           normalizedUpper.contains("APROVEITE 100% DE GANHOS") ||
           normalizedUpper.contains("FICAR ONLINE") ||
           normalizedUpper.contains("TOQUE PARA FICAR ONLINE") ||
           normalizedUpper.contains("VOCE ESTA OFFLINE") {
            return true
        }

        for line in cleanLines {
            let norm = Self.stripDiacritics(line.uppercased())
            if norm == "BUSCANDO" || norm == "BUSCANDO..." {
                return true
            }
        }

        let nsRange = NSRange(upper.startIndex..<upper.endIndex, in: upper)
        if Self.idleSurgeBadgeRegex.firstMatch(in: upper, options: [], range: nsRange) != nil {
            return true
        }

        return false
    }

    private func isOtherNonDriverApp(_ normalizedUpper: String) -> Bool {
        return normalizedUpper.contains("WHATSAPP") ||
               normalizedUpper.contains("DIGITE UMA MENSAGEM") ||
               normalizedUpper.contains("INSTAGRAM") ||
               normalizedUpper.contains("TELEGRAM") ||
               normalizedUpper.contains("BUSCAR APPS") ||
               normalizedUpper.contains("BIBLIOTECA DE APPS") ||
               normalizedUpper.contains("CONVERSAS") ||
               normalizedUpper.contains("COMUNIDADES") ||
               normalizedUpper.contains("REELS") ||
               normalizedUpper.contains("STORIES") ||
               normalizedUpper.contains("SEGUIDORES") ||
               normalizedUpper.contains("YOUTUBE") ||
               normalizedUpper.contains("TIKTOK") ||
               normalizedUpper.contains("FACEBOOK") ||
               normalizedUpper.contains("SPOTIFY") ||
               normalizedUpper.contains("SAFARI") ||
               normalizedUpper.contains("WAZE") ||
               normalizedUpper.contains("GOOGLE MAPS") ||
               normalizedUpper.contains("ROTAS ALTERNATIVAS") ||
               normalizedUpper.contains("EVITAR PEDAGIOS") ||
               normalizedUpper.contains("ALERTA DE POLICIA") ||
               normalizedUpper.contains("BUSCAR NO MAPS") ||
               normalizedUpper.contains("DESLIZE PARA CIMA PARA DESBLOQUEAR") ||
               normalizedUpper.contains("CENTRAL DE CONTROLE") ||
               normalizedUpper.contains("NUBANK") ||
               normalizedUpper.contains("MERCADO PAGO") ||
               normalizedUpper.contains("BRADESCO") ||
               normalizedUpper.contains("SANTANDER") ||
               normalizedUpper.contains("PICPAY") ||
               normalizedUpper.contains("IFOOD") ||
               normalizedUpper.contains("NETFLIX") ||
               normalizedUpper.contains("GMAIL") ||
               normalizedUpper.contains("APP STORE")
    }

    /// A tela cita palavras próprias de app de corrida (Uber/99). Telas de chat, redes sociais, Maps etc. normalmente não têm.
    private func hasDriverContext(_ normalizedUpper: String) -> Bool {
        let range = NSRange(normalizedUpper.startIndex..<normalizedUpper.endIndex, in: normalizedUpper)
        return normalizedUpper.contains("UBER") ||
               Self.standalone99Regex.firstMatch(in: normalizedUpper, options: [], range: range) != nil ||
               normalizedUpper.contains("PASSAGEIRO") ||
               normalizedUpper.contains("CORRIDA") ||
               normalizedUpper.contains("VIAGEM") ||
               normalizedUpper.contains("MOTORISTA") ||
               normalizedUpper.contains("EMBARQUE")
    }

    /// Na 99 Motorista, a tela de deslocamento até o passageiro muitas vezes não imprime "99" nem "Corrida" — mostra
    /// o endereço da rua + botões de mapa/contato ("Ir", "Navegar", "Ligar", "Mensagem", "Deslize após chegar", "min", "km").
    /// Como `isOtherNonDriverApp` já bloqueia WhatsApp/Instagram/Waze/Maps, isso garante que o aceite da 99 não falhe.
    private func hasMapOrTripUIContext(_ normalizedUpper: String) -> Bool {
        let hasStreetOrRoute = normalizedUpper.contains("AVENIDA ") ||
                               normalizedUpper.contains("AV. ") ||
                               normalizedUpper.contains("RUA ") ||
                               normalizedUpper.contains("TRAVESSA ") ||
                               normalizedUpper.contains("RODOVIA ") ||
                               normalizedUpper.contains("ALAMEDA ")
        let hasNavAction = normalizedUpper.contains("NAVEGAR") ||
                           normalizedUpper.contains("CHEGUEI") ||
                           normalizedUpper.contains("KM/H") ||
                           normalizedUpper.contains("RECENTRALIZAR") ||
                           normalizedUpper.contains("SEGURANCA") ||
                           normalizedUpper.contains("MIN")
        let has99PickupDrawer = normalizedUpper.contains("DESLIZE APOS") ||
                                normalizedUpper.contains("DESLIZE AO") ||
                                (normalizedUpper.contains("LIGAR") && normalizedUpper.contains("MENSAGEM")) ||
                                (normalizedUpper.contains("LIGAR") && normalizedUpper.contains("CHAT"))
        return (hasStreetOrRoute && hasNavAction) || has99PickupDrawer
    }

    /// A tela parece um card de oferta (preço + trajeto + botão), mesmo que o parser não tenha conseguido montá-lo.
    private func looksLikeOfferScreen(_ normalizedUpper: String) -> Bool {
        let hasMoney = normalizedUpper.contains("R$") || normalizedUpper.contains("RS ")
        let hasTrip = normalizedUpper.contains("KM") && normalizedUpper.contains("MIN")
        let hasButton = normalizedUpper.contains("ACEITAR") || normalizedUpper.contains("NEGOCIA") ||
                        normalizedUpper.contains("PGTO") || normalizedUpper.contains("CORRIDAS")
        return hasMoney && hasTrip && hasButton
    }

    /// Extrai a rua de embarque e palavras-chave significativas do embarque e do destino
    private func extractAddressTokens(from lines: [RecognizedLine]) -> (street: String, pickupKeywords: [String], destKeywords: [String]) {
        var stepIndices: [Int] = []
        var inlineAddresses: [Int: String] = [:]

        for (i, line) in lines.enumerated() {
            let text = line.text
            let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
            if let match = Self.stepInsideParenRegex.firstMatch(in: text, options: [], range: nsRange) ??
                           Self.stepOutsideParenRegex.firstMatch(in: text, options: [], range: nsRange) {
                stepIndices.append(i)
                // Na Lista da 99, o endereço muitas vezes começa na MESMA linha após o parêntese:
                // ex: "(7 min 2,8 km) Loja 2A, Avenida Álvaro Carvalho Barbosa, 2257"
                let endPos = match.range.location + match.range.length
                if endPos < nsRange.length,
                   let afterRange = Range(NSRange(location: endPos, length: nsRange.length - endPos), in: text) {
                    let remainder = String(text[afterRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if remainder.count >= 5 {
                        inlineAddresses[i] = remainder
                    }
                }
            }
        }

        var pickupRaw = ""
        var destRaw = ""

        if let firstStepIdx = stepIndices.first {
            if let inline = inlineAddresses[firstStepIdx] {
                pickupRaw = inline
            } else if (firstStepIdx + 1) < lines.count && !stepIndices.contains(firstStepIdx + 1) {
                pickupRaw = lines[firstStepIdx + 1].text
            }
        }

        if stepIndices.count >= 2 {
            let secondStepIdx = stepIndices[1]
            if let inline = inlineAddresses[secondStepIdx] {
                destRaw = inline
            } else if (secondStepIdx + 1) < lines.count && !stepIndices.contains(secondStepIdx + 1) {
                destRaw = lines[secondStepIdx + 1].text
            }
        }

        let finalStreet = Self.choosePickupStreet(from: pickupRaw)

        return (finalStreet, Self.extractSignificantWords(from: pickupRaw), Self.extractSignificantWords(from: destRaw))
    }

    /// Escolhe o trecho do endereço que é a RUA (ex.: "Loja 2A, Avenida Álvaro Carvalho Barbosa, 2257" → "AVENIDA ALVARO CARVALHO BARBOSA"),
    /// em vez de usar cegamente o primeiro pedaço antes da vírgula (que pode ser "Loja 2A", "Casa 3" etc.).
    private static func choosePickupStreet(from rawAddress: String) -> String {
        let parts = rawAddress.components(separatedBy: ",")
        let streetPrefixes = ["AVENIDA", "AV.", "AV ", "RUA", "R. ", "TRAVESSA", "TV.", "PASSAGEM", "RODOVIA", "ROD.", "ESTRADA", "ALAMEDA", "PRACA"]

        for part in parts {
            let norm = stripDiacritics(part.uppercased()).trimmingCharacters(in: .whitespacesAndNewlines)
            if norm.count >= 6, streetPrefixes.contains(where: { norm.hasPrefix($0) }) {
                return String(norm.prefix(28))
            }
        }

        let first = stripDiacritics((parts.first ?? rawAddress).uppercased()).trimmingCharacters(in: .whitespacesAndNewlines)
        if first.count >= 5 && !first.contains("PARADA") && !first.contains("ACEITAR") {
            return String(first.prefix(28))
        }
        return ""
    }

    private static func extractSignificantWords(from address: String) -> [String] {
        let stopWords: Set<String> = [
            "AVENIDA", "RUA", "TRAVESSA", "PASSAGEM", "RODOVIA", "ESTRADA", "ALAMEDA", "PRACA",
            "LOJA", "CASA", "BLOCO", "APTO", "CONJUNTO", "HABITACIONAL", "BAIRRO", "CENTRO",
            "CENTRAL", "MACAPA", "INFRAERO", "JARDIM", "PARADA", "PARADAS", "ACEITAR"
        ]
        let norm = stripDiacritics(address.uppercased())
        let parts = norm.components(separatedBy: CharacterSet.alphanumerics.inverted)
        var words: [String] = []
        for p in parts where p.count >= 5 && !stopWords.contains(p) {
            if Int(p) == nil && !words.contains(p) {
                words.append(p)
            }
        }
        return Array(words.prefix(4))
    }

    private static func stripDiacritics(_ text: String) -> String {
        text.folding(options: .diacriticInsensitive, locale: Locale(identifier: "pt_BR"))
    }

    private func checkAndClearStaleCard(now: TimeInterval) {
        if !didSendClearCard && (now - lastValidOfferSeenTime) >= 7.0 {
            didSendClearCard = true
            sendPingStatus(status: "CLEAR_CARD")
        }
    }

    private func isInsideOwnAppOrHistoryScreen(_ screenText: String) -> Bool {
        let upper = Self.stripDiacritics(screenText.uppercased())

        let hasOwnTabBar = upper.contains("PAINEL") && upper.contains("GANHOS") && upper.contains("AJUSTES")
        if hasOwnTabBar ||
           upper.contains("UBER & 99 PROFIT AUTO") ||
           upper.contains("METAS & CARRO") ||
           upper.contains("METAS DE LUCRATIVIDADE") ||
           upper.contains("FILTROS DE OFERTA") ||
           upper.contains("VEICULO E COMBUSTIVEL") ||
           upper.contains("MONITORAMENTO AO VIVO") ||
           upper.contains("LEITOR DESLIGADO") ||
           upper.contains("INICIAR LEITOR") ||
           upper.contains("PARAR LEITOR") ||
           upper.contains("TURNO ATUAL") ||
           upper.contains("ULTIMA OFERTA") ||
           upper.contains("OFERTAS LIDAS HOJE") ||
           upper.contains("OFERTAS REGISTRADAS") ||
           upper.contains("CORRIDAS ACEITAS") ||
           upper.contains("CORRIDAS DO TURNO") ||
           upper.contains("GANHOS DO TURNO") ||
           upper.contains("LUCRO LIVRE DO TURNO") ||
           upper.contains("LUCRO LIVRE NO BOLSO") ||
           upper.contains("LUCRO ACUMULADO") ||
           upper.contains("GASTOS EXTRAS DO DIA") ||
           upper.contains("LANCAR CORRIDA") ||
           upper.contains("REGISTRAR CORRIDA") ||
           upper.contains("TESTAR FUNCIONAMENTO") ||
           upper.contains("SIMULAR CORRIDA") ||
           upper.contains("SIMULAR OFERTA") ||
           upper.contains("DIAGNOSTICO OCR") ||
           upper.contains("CONSOLE DE DIAGNOSTICO") ||
           upper.contains("TEXTO LIDO DA TELA") ||
           upper.contains("2º PLANO SEMPRE ATIVO") {
            return true
        }

        if upper.contains("HISTORICO DE VIAGENS") ||
           upper.contains("HISTORICO DE CORRIDAS") ||
           upper.contains("DETALHES DOS GANHOS") ||
           upper.contains("RESUMO DE GANHOS") {
            return true
        }

        return false
    }

    private func isSelfOverlayLine(_ line: String) -> Bool {
        let upper = Self.stripDiacritics(line.uppercased())
        return upper.contains("PROFIT ATIVO") ||
               upper.contains("PROFIT •") ||
               upper.contains("PROFIT PARADO") ||
               upper.contains("TOQUE EM INICIAR LEITOR") ||
               upper.contains("TURNO •") ||
               ((upper.contains("R$") || upper.contains("RS")) && upper.contains("LIVRE")) ||
               ((upper.contains("R$") || upper.contains("RS")) && upper.contains("/H")) ||
               upper.contains("99 • ACEITAR") ||
               upper.contains("99 • ATENCAO") ||
               upper.contains("99 • RECUSAR") ||
               upper.contains("99 ACEITAR") ||
               upper.contains("99 ATENCAO") ||
               upper.contains("99 RECUSAR") ||
               upper.contains("UBER • ACEITAR") ||
               upper.contains("UBER • ATENCAO") ||
               upper.contains("UBER • RECUSAR") ||
               upper.contains("UBER ACEITAR") ||
               upper.contains("UBER ATENCAO") ||
               upper.contains("UBER RECUSAR") ||
               upper.contains("UBER & 99 PROFIT") ||
               upper.contains("UBERPROFIT") ||
               upper.contains("MONITORANDO OFERTAS") ||
               upper.contains("EM TEMPO REAL") ||
               upper.contains("SALVA NOS GANHOS") ||
               upper.contains("CORRIDA REGISTRADA") ||
               upper.contains("LUCRO R$") ||
               upper.contains("LUCRO LIVRE") ||
               upper.contains("COMB. -R$") ||
               upper.contains("COMB, -R$") ||
               upper.contains("COMB -R$") ||
               upper.contains("GASOLINA: -R$") ||
               upper.contains("KM TOTAL") ||
               upper.contains("TARIFA R$") ||
               upper.contains("• ACEITAR •") ||
               upper.contains("• RECUSAR •") ||
               upper.contains("• ATENCAO •") ||
               upper.contains("[UBER]") ||
               upper.contains("[99]")
    }

    private func extractMainFareBRL(from lines: [RecognizedLine]) -> Double? {
        let fullJoined = lines.map(\.text).joined(separator: "\n")
        let fullNsRange = NSRange(fullJoined.startIndex..<fullJoined.endIndex, in: fullJoined)

        if let match = Self.acceptButtonPriceRegex.firstMatch(in: fullJoined, options: [], range: fullNsRange),
           match.numberOfRanges > 1,
           let range = Range(match.range(at: 1), in: fullJoined) {
            let rawValue = fullJoined[range]
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: ",", with: ".")
            if let value = Double(rawValue), value >= 4.5, value <= 950.0 {
                return value
            }
        }

        var candidates: [(value: Double, height: CGFloat, midY: CGFloat)] = []

        for line in lines {
            if let val = extractFareFromSingleLine(line) {
                candidates.append((value: val, height: line.height, midY: line.midY))
            }
        }

        guard !candidates.isEmpty else { return nil }

        let maxHeight = candidates.map(\.height).max() ?? 0
        let prominent = candidates.filter { $0.height >= maxHeight * 0.70 }

        if let topProminent = prominent.max(by: { $0.midY < $1.midY }) {
            return topProminent.value
        }

        return candidates.max(by: { $0.height < $1.height })?.value
    }

    private func extractStructuredSteps(from fullText: String) -> (Double, Double, Double, Int, Int, Int, Int) {
        let nsFullRange = NSRange(fullText.startIndex..<fullText.endIndex, in: fullText)

        var summaryResult: (min: Int, km: Double)? = nil
        if let match = Self.uberSummaryRegex.firstMatch(in: fullText, options: [], range: nsFullRange) {
            var hours = 0
            if let hRange = Range(match.range(at: 1), in: fullText), let h = Int(fullText[hRange]) {
                hours = h
            }
            if let mRange = Range(match.range(at: 2), in: fullText),
               let mins = Int(fullText[mRange]),
               let dRange = Range(match.range(at: 3), in: fullText),
               let uRange = Range(match.range(at: 4), in: fullText),
               let distVal = Double(fullText[dRange].replacingOccurrences(of: ",", with: ".")) {
                let unit = fullText[uRange].lowercased()
                let km = (unit == "m") ? (distVal / 1000.0) : distVal
                let totalMins = (hours * 60) + mins
                if km > 0 && totalMins > 0 {
                    summaryResult = (min: totalMins, km: km)
                }
            }
        }

        var steps: [(min: Int, km: Double)] = []

        for regex in [Self.stepOutsideParenRegex, Self.stepInsideParenRegex] {
            let matches = regex.matches(in: fullText, options: [], range: nsFullRange)
            for match in matches {
                var hours = 0
                if let hRange = Range(match.range(at: 1), in: fullText), let h = Int(fullText[hRange]) {
                    hours = h
                }
                guard let mRange = Range(match.range(at: 2), in: fullText),
                      let mins = Int(fullText[mRange]),
                      let dRange = Range(match.range(at: 3), in: fullText),
                      let uRange = Range(match.range(at: 4), in: fullText),
                      let distVal = Double(fullText[dRange].replacingOccurrences(of: ",", with: ".")) else { continue }

                let unit = fullText[uRange].lowercased()
                let distKm = (unit == "m") ? (distVal / 1000.0) : distVal
                let totalMins = (hours * 60) + mins

                if distKm > 0 && totalMins > 0 {
                    steps.append((min: totalMins, km: distKm))
                }
            }
        }

        if steps.count < 2 {
            var looseSteps: [(min: Int, km: Double)] = []
            let matches = Self.stepLooseRegex.matches(in: fullText, options: [], range: nsFullRange)
            for match in matches {
                var hours = 0
                if let hRange = Range(match.range(at: 1), in: fullText), let h = Int(fullText[hRange]) {
                    hours = h
                }
                guard let mRange = Range(match.range(at: 2), in: fullText),
                      let mins = Int(fullText[mRange]),
                      let dRange = Range(match.range(at: 3), in: fullText),
                      let uRange = Range(match.range(at: 4), in: fullText),
                      let distVal = Double(fullText[dRange].replacingOccurrences(of: ",", with: ".")) else { continue }

                let unit = fullText[uRange].lowercased()
                let distKm = (unit == "m") ? (distVal / 1000.0) : distVal
                let totalMins = (hours * 60) + mins

                if distKm > 0 && totalMins > 0 {
                    // Nunca reaproveita a linha de resumo da Uber como passo individual
                    if let summary = summaryResult, totalMins == summary.min && abs(distKm - summary.km) < 0.05 {
                        continue
                    }
                    looseSteps.append((min: totalMins, km: distKm))
                }
            }
            if looseSteps.count > steps.count {
                steps = looseSteps
            }
        }

        if steps.count >= 2 {
            let pKm = steps[0].km
            let tKm = steps[1].km
            let pMin = steps[0].min
            let tMin = steps[1].min
            let sumKm = pKm + tKm
            let sumMin = pMin + tMin

            if let summary = summaryResult, summary.km > sumKm {
                return (pKm, summary.km - pKm, summary.km, pMin, max(summary.min - pMin, 1), summary.min, 2)
            }
            return (pKm, tKm, sumKm, pMin, tMin, sumMin, 2)
        }

        if let summary = summaryResult {
            if let firstStep = steps.first, summary.km > firstStep.km {
                let tripKm = summary.km - firstStep.km
                let tripMin = max(summary.min - firstStep.min, 1)
                return (firstStep.km, tripKm, summary.km, firstStep.min, tripMin, summary.min, 2)
            }
            return (0.0, summary.km, summary.km, 0, summary.min, summary.min, 1)
        }

        if let onlyStep = steps.first {
            return (0.0, onlyStep.km, onlyStep.km, 0, onlyStep.min, onlyStep.min, 1)
        }

        return (0, 0, 0, 0, 0, 0, 0)
    }

    // MARK: - Debouncing
    private func computeOfferHash(fare: Double, totalKm: Double, totalMin: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(Int((fare * 100).rounded()))
        hasher.combine(Int((totalKm * 10).rounded()))
        hasher.combine(totalMin)
        return hasher.finalize()
    }

    private func pruneExpiredHashes(now: TimeInterval) {
        recentOfferHashes = recentOfferHashes.filter { (_, timestamp) in
            (now - timestamp) < debounceInterval
        }
    }

    // MARK: - Envio UDP Local (127.0.0.1:9876) Thread-Safe na processingQueue com Auto-Reconexão e Burst 3x
    private func setupUDPConnectionOnQueue() {
        udpConnection?.cancel()
        let connection = NWConnection(host: udpHost, port: udpPort, using: .udp)
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.udpConnection = nil
            default:
                break
            }
        }
        connection.start(queue: processingQueue)
        self.udpConnection = connection
    }

    private func sendRawUDP(_ data: Data) {
        processingQueue.async { [weak self] in
            guard let self else { return }
            if self.udpConnection == nil {
                self.setupUDPConnectionOnQueue()
            }
            self.udpConnection?.send(content: data, completion: .contentProcessed({ [weak self] error in
                if error != nil {
                    self?.setupUDPConnectionOnQueue()
                    self?.udpConnection?.send(content: data, completion: .contentProcessed({ _ in }))
                }
            }))
        }
    }

    private func sendOfferViaUDP(_ payload: RideOfferPayload) {
        guard let data = try? JSONEncoder().encode(payload) else { return }
        sendRawUDP(data)
    }

    private func sendAcceptedOfferViaUDP(_ offer: RideOfferPayload, reason: String) {
        let packet = AcceptedRideEventPayload(
            status: "RIDE_ACCEPTED",
            triggerReason: reason,
            offer: offer,
            previousOfferTimestamp: nil
        )
        guard let data = try? JSONEncoder().encode(packet) else {
            sendPingStatus(status: "RIDE_ACCEPTED")
            return
        }
        sendRawUDP(data)
        processingQueue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.sendRawUDP(data)
        }
        processingQueue.asyncAfter(deadline: .now() + 1.10) { [weak self] in
            self?.sendRawUDP(data)
        }
    }

    private func sendMaybeAcceptedViaUDP(_ offer: RideOfferPayload, reason: String) {
        let packet = AcceptedRideEventPayload(
            status: "RIDE_MAYBE_ACCEPTED",
            triggerReason: reason,
            offer: offer,
            previousOfferTimestamp: nil
        )
        guard let data = try? JSONEncoder().encode(packet) else { return }
        sendRawUDP(data)
        processingQueue.asyncAfter(deadline: .now() + 0.45) { [weak self] in
            self?.sendRawUDP(data)
        }
    }

    private func sendAcceptedCorrectionViaUDP(_ correctOffer: RideOfferPayload, previousTimestamp: TimeInterval, reason: String) {
        let packet = AcceptedRideEventPayload(
            status: "RIDE_ACCEPTED_CORRECTION",
            triggerReason: reason,
            offer: correctOffer,
            previousOfferTimestamp: previousTimestamp
        )
        guard let data = try? JSONEncoder().encode(packet) else { return }
        sendRawUDP(data)
        processingQueue.asyncAfter(deadline: .now() + 0.50) { [weak self] in
            self?.sendRawUDP(data)
        }
    }

    private func sendTextStatus(status: String, text: String) {
        let packet: [String: String] = ["status": status, "text": text]
        guard let data = try? JSONSerialization.data(withJSONObject: packet, options: []) else { return }
        sendRawUDP(data)
    }

    private func sendPingStatus(status: String) {
        let packet: [String: String] = ["status": status]
        guard let data = try? JSONSerialization.data(withJSONObject: packet, options: []) else { return }
        sendRawUDP(data)
    }
}
