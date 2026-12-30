import UIKit
import WebKit

// This app accepts one synthetic order from the local test runner. It never
// needs an account, an external checkout host or a real payment instrument.
private struct Order {
    let port: Int
    let reference: String
    let action: URL
    let origin: URL
    let form: String

    init?(_ info: [String: Any]) {
        guard let port = info["CheckoutPort"] as? Int, (1...65535).contains(port),
              let origin = URL(string: "http://127.0.0.1:\(port)"),
              let reference = info["CheckoutReference"] as? String,
              reference.range(of: #"^[a-zA-Z0-9_-]{1,64}$"#, options: .regularExpression) != nil,
              let path = info["CheckoutPath"] as? String,
              path.range(of: #"^/[a-zA-Z0-9._/-]{1,180}$"#, options: .regularExpression) != nil,
              !path.contains(".."), !path.contains("//"),
              let action = URL(string: origin.absoluteString + path) else { return nil }
        self.port = port
        self.reference = reference
        self.action = action
        self.origin = origin
        let expected = """
        <html><body onload="document.forms[0].submit()"><form method="POST" action="\(action.absoluteString)"><input type="hidden" name="CountryCode" value="BR"><input type="hidden" name="PaymentRef" value="\(reference)"></form></body></html>
        """
        // A supplied form must match the local form byte for byte.
        let supplied = info["CheckoutForm"] as? String ?? expected
        guard supplied.utf8.elementsEqual(expected.utf8) else { return nil }
        self.form = supplied
    }

    func contains(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port == port &&
            url.user == nil && url.password == nil && url.fragment == nil
    }

    func outcome(_ url: URL) -> String? {
        guard contains(url), url.path == "/result",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              query.count == 3, let status = query.first(where: { $0.name == "StatusCode" })?.value,
              query.contains(URLQueryItem(name: "pwsStatus", value: status)),
              query.contains(URLQueryItem(name: "transactionId", value: reference)),
              ["AUTHORIZED", "CANCELLED", "REFUSED"].contains(status) else { return nil }
        return status
    }
}

private final class Checkout: UIViewController, WKNavigationDelegate {
    private let order = Order(Bundle.main.infoDictionary ?? [:])
    private let card = UIView()
    private let panel = UIStackView()
    private let heading = UILabel()
    private let detail = UILabel()
    private let symbol = UIImageView()
    private let start = UIButton(type: .system)
    private let teal = UIColor(red: 0.0, green: 0.40, blue: 0.36, alpha: 1)
    private let ink = UIColor(red: 0.055, green: 0.14, blue: 0.21, alpha: 1)
    private var browser: WKWebView?
    private var submitted = false
    private var redirected = false
    private var loaded = false

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .light
        view.backgroundColor = UIColor(red: 0.95, green: 0.97, blue: 0.97, alpha: 1)
        let title = UILabel()
        title.font = .systemFont(ofSize: 32, weight: .bold)
        title.text = "Pix"
        title.textColor = ink
        let badge = UILabel()
        badge.font = .systemFont(ofSize: 12, weight: .semibold)
        badge.text = "SIMULAÇÃO LOCAL"
        badge.textColor = teal
        let bar = UIStackView(arrangedSubviews: [title, UIView(), badge])
        bar.alignment = .center
        card.backgroundColor = .white
        card.layer.cornerRadius = 24
        card.layer.cornerCurve = .continuous
        heading.font = .systemFont(ofSize: 24, weight: .bold)
        heading.textColor = ink
        heading.accessibilityIdentifier = "checkout-state"
        detail.font = .systemFont(ofSize: 16)
        detail.textColor = .secondaryLabel
        detail.accessibilityIdentifier = "checkout-detail"
        for label in [heading, detail] {
            label.numberOfLines = 0
            label.textAlignment = .center
        }
        panel.axis = .vertical
        panel.alignment = .center
        panel.spacing = 14
        symbol.preferredSymbolConfiguration = .init(pointSize: 44, weight: .medium)
        [symbol, heading, detail].forEach { panel.addArrangedSubview($0) }
        var style = UIButton.Configuration.filled()
        style.title = "Abrir Pix"
        style.baseBackgroundColor = teal
        style.cornerStyle = .capsule
        start.configuration = style
        start.accessibilityIdentifier = "checkout-open"
        start.addTarget(self, action: #selector(openCheckout), for: .touchUpInside)
        [bar, card, start].forEach { view.addSubview($0) }
        card.addSubview(panel)
        [bar, card, panel, start].forEach { $0.translatesAutoresizingMaskIntoConstraints = false }
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: safe.topAnchor, constant: 18),
            bar.leadingAnchor.constraint(equalTo: safe.leadingAnchor, constant: 24),
            bar.trailingAnchor.constraint(equalTo: safe.trailingAnchor, constant: -24),
            card.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 26),
            card.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            card.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            panel.topAnchor.constraint(equalTo: card.topAnchor, constant: 36),
            panel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 20),
            panel.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -20),
            panel.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -36),
            start.topAnchor.constraint(equalTo: card.bottomAnchor, constant: 22),
            start.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            start.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            start.heightAnchor.constraint(equalToConstant: 54),
        ])
        if order == nil {
            show("Servidor indisponível", "Inicie a demonstração com o servidor local.", "wifi.slash")
        } else {
            show("R$ 89,90", "Pagamento fictício pelo WebKit.\nNenhum valor será transferido.", "qrcode")
            start.isHidden = false
        }
    }

    private func show(_ title: String, _ message: String, _ icon: String, success: Bool = false) {
        browser?.navigationDelegate = nil
        browser?.removeFromSuperview()
        browser = nil
        card.isHidden = false
        heading.text = title
        detail.text = message
        symbol.image = UIImage(systemName: icon)
        symbol.tintColor = success || icon == "qrcode" ? teal : .systemOrange
        start.isHidden = true
    }

    @objc private func openCheckout() {
        guard let order, !start.isHidden, browser == nil else { return }
        start.isHidden = true
        card.isHidden = true
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        browser = web
        web.navigationDelegate = self
        web.accessibilityIdentifier = "checkout-web"
        web.translatesAutoresizingMaskIntoConstraints = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 78),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        web.loadHTMLString(order.form, baseURL: order.origin)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard webView === browser, let order, let url = action.request.url,
              action.targetFrame?.isMainFrame == true else { return decisionHandler(.cancel) }
        if !submitted && url.absoluteString == "about:blank" { return decisionHandler(.allow) }
        guard order.contains(url) else {
            decisionHandler(.cancel)
            return show("Endereço bloqueado", "A navegação saiu do servidor local.", "lock.shield")
        }
        if url.path == "/result" {
            decisionHandler(.cancel)
            guard submitted, redirected, loaded, let status = order.outcome(url) else {
                return show("Retorno inválido", "O resultado não corresponde ao pedido.", "xmark.shield")
            }
            switch status {
            case "AUTHORIZED":
                show("Pix autorizado", "R$ 89,90 · Simulação concluída.", "checkmark.circle.fill", success: true)
            case "CANCELLED":
                show("Pix cancelado", "A simulação foi cancelada.", "xmark.circle")
            default:
                show("Pix expirado", "O prazo da simulação terminou.", "clock")
            }
            return
        }
        if action.request.httpMethod == "POST" {
            guard !submitted, url == order.action else {
                decisionHandler(.cancel)
                return show("Pedido inválido", "O formulário foi rejeitado.", "exclamationmark.triangle")
            }
            submitted = true
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        if webView === browser && submitted { redirected = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === browser && redirected { loaded = true }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === browser else { return }
        let stage = submitted ? "Após o envio do formulário." : "Antes do envio do formulário."
        show("WebKit encerrado", stage + "\nNenhum retorno foi confirmado.", "exclamationmark.triangle")
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if webView === browser && (error as NSError).code != NSURLErrorCancelled {
            show("Falha de navegação", "Erro local \((error as NSError).code).", "exclamationmark.triangle")
        }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        self.webView(webView, didFail: navigation, withError: error)
    }
}

@objc(CheckoutScene)
final class CheckoutScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.rootViewController = Checkout()
        self.window = window
        window.makeKeyAndVisible()
    }
}

@main
final class CheckoutApp: UIResponder, UIApplicationDelegate {}
