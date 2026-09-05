// A three-screen onboarding flow, built for the simulator acceptance check.
//
// Deliberately plain UIKit with explicit accessibility labels: the point of the fixture is to give
// the robot a real iOS app whose screens it must recognise and advance, not to be a nice app. Each
// screen names itself so the check can assert *which* screen is showing, not merely that something
// changed.
import UIKit

final class OnboardingViewController: UIViewController {

    private let steps = [
        (title: "Welcome to Onboarding", button: "Continue"),
        (title: "Enable Notifications", button: "Allow"),
        (title: "Choose a Plan", button: "Start Free Trial"),
    ]
    private var step = 0

    private let titleLabel = UILabel()
    private let actionButton = UIButton(type: .system)
    private let progressLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .white

        titleLabel.font = .systemFont(ofSize: 28, weight: .semibold)
        titleLabel.textColor = .black
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityIdentifier = "onboarding.title"

        progressLabel.font = .systemFont(ofSize: 15)
        progressLabel.textColor = .darkGray
        progressLabel.textAlignment = .center
        progressLabel.accessibilityIdentifier = "onboarding.progress"

        actionButton.titleLabel?.font = .systemFont(ofSize: 20, weight: .medium)
        actionButton.addTarget(self, action: #selector(advance), for: .touchUpInside)
        actionButton.accessibilityIdentifier = "onboarding.action"

        let stack = UIStackView(arrangedSubviews: [titleLabel, progressLabel, actionButton])
        stack.axis = .vertical
        stack.spacing = 32
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.widthAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.8),
        ])
        render()
    }

    @objc private func advance() {
        step += 1
        render()
    }

    private func render() {
        if step < steps.count {
            titleLabel.text = steps[step].title
            actionButton.setTitle(steps[step].button, for: .normal)
            actionButton.isHidden = false
            progressLabel.text = "Step \(step + 1) of \(steps.count)"
        } else {
            titleLabel.text = "Onboarding Complete"
            progressLabel.text = "You are all set"
            actionButton.isHidden = true
        }
        UIAccessibility.post(notification: .layoutChanged, argument: nil)
    }
}

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = OnboardingViewController()
        window.makeKeyAndVisible()
        self.window = window
        return true
    }
}
