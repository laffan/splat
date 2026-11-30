// Type-checking stub of the subset of UIKit used by the app. Not runnable.
@_exported import Foundation
public typealias CGFloat = Double
public struct CGPoint: Equatable { public var x: CGFloat; public var y: CGFloat; public init(x: CGFloat, y: CGFloat) { self.x = x; self.y = y }; public static let zero = CGPoint(x: 0, y: 0) }
public struct CGSize: Equatable { public var width: CGFloat; public var height: CGFloat; public init(width: CGFloat, height: CGFloat) { self.width = width; self.height = height }; public static let zero = CGSize(width: 0, height: 0) }
public struct CGVector { public var dx: CGFloat; public var dy: CGFloat }
public struct CGRect { public var origin: CGPoint; public var size: CGSize; public static let zero = CGRect(origin: .zero, size: .zero); public var width: CGFloat { size.width }; public var height: CGFloat { size.height }
  public init(origin: CGPoint, size: CGSize) { self.origin = origin; self.size = size }
  public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) { origin = CGPoint(x: x, y: y); size = CGSize(width: width, height: height) }
  public var minX: CGFloat { origin.x }; public var minY: CGFloat { origin.y }; public var maxX: CGFloat { origin.x + size.width }; public var maxY: CGFloat { origin.y + size.height }
  public var midX: CGFloat { origin.x + size.width / 2 }; public var midY: CGFloat { origin.y + size.height / 2 }
  public func contains(_ p: CGPoint) -> Bool { true }; public func intersection(_ r: CGRect) -> CGRect { self }
  public func insetBy(dx: CGFloat, dy: CGFloat) -> CGRect { self } }
public class CGColor {}
public class NSCoder {}
public struct Selector { public init(_ s: String) {} }
public class NSLayoutAnchor<T> { public func constraint(equalTo a: NSLayoutAnchor<T>, constant: CGFloat = 0) -> NSLayoutConstraint { NSLayoutConstraint() }
  public func constraint(greaterThanOrEqualTo a: NSLayoutAnchor<T>, constant: CGFloat = 0) -> NSLayoutConstraint { NSLayoutConstraint() }
  public func constraint(lessThanOrEqualTo a: NSLayoutAnchor<T>, constant: CGFloat = 0) -> NSLayoutConstraint { NSLayoutConstraint() } }
public class NSLayoutXAxisAnchor: NSLayoutAnchor<NSLayoutXAxisAnchor> {}
public class NSLayoutYAxisAnchor: NSLayoutAnchor<NSLayoutYAxisAnchor> {}
public class NSLayoutDimension: NSLayoutAnchor<NSLayoutDimension> {
  public func constraint(equalToConstant c: CGFloat) -> NSLayoutConstraint { NSLayoutConstraint() }
  public func constraint(greaterThanOrEqualToConstant c: CGFloat) -> NSLayoutConstraint { NSLayoutConstraint() }
  public func constraint(lessThanOrEqualTo a: NSLayoutDimension, multiplier: CGFloat) -> NSLayoutConstraint { NSLayoutConstraint() } }
public struct UILayoutPriority { public init() {}; public init(_ v: Float) {}
  public static let defaultHigh = UILayoutPriority(); public static let defaultLow = UILayoutPriority(); public static let required = UILayoutPriority() }
public class NSLayoutConstraint { public var isActive = false; public var priority = UILayoutPriority.required; public class func activate(_ c: [NSLayoutConstraint]) {} }
public class UILayoutGuide { public var topAnchor = NSLayoutYAxisAnchor(); public var leadingAnchor = NSLayoutXAxisAnchor(); public var trailingAnchor = NSLayoutXAxisAnchor() }
public class UIColor { public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {}; public init(white: CGFloat, alpha: CGFloat) {}
  public static var darkGray: UIColor { UIColor(white: 0.3, alpha: 1) }; public static var systemRed: UIColor { UIColor(white: 0, alpha: 1) }
  public static var white: UIColor { UIColor(white: 1, alpha: 1) }; public static var clear: UIColor { UIColor(white: 0, alpha: 0) }
  public var cgColor: CGColor { CGColor() }
  @discardableResult public func getRed(_ r: UnsafeMutablePointer<CGFloat>, green: UnsafeMutablePointer<CGFloat>, blue: UnsafeMutablePointer<CGFloat>, alpha: UnsafeMutablePointer<CGFloat>) -> Bool { true } }
public class CALayer { public var cornerRadius: CGFloat = 0; public var borderWidth: CGFloat = 0; public var borderColor: CGColor? }
public struct UIViewAutoresizing: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }
  public static let flexibleWidth = UIViewAutoresizing(rawValue: 2); public static let flexibleHeight = UIViewAutoresizing(rawValue: 16) }
public class UIScreen { public var nativeBounds: CGRect = .zero }
public class UIWindowScene { public var screen: UIScreen = UIScreen() }
public class UIWindow { public var windowScene: UIWindowScene? }
public enum UITouchType: Int { case direct, indirect, pencil }
public class UITouch: Hashable { public typealias TouchType = UITouchType; public var type: UITouchType = .direct; public var force: CGFloat = 0; public var maximumPossibleForce: CGFloat = 0
  public func location(in view: UIView?) -> CGPoint { .zero }
  public var altitudeAngle: CGFloat = 0; public var timestamp: Double = 0
  public func preciseLocation(in view: UIView?) -> CGPoint { .zero }
  public func azimuthUnitVector(in view: UIView?) -> CGVector { CGVector(dx: 1, dy: 0) }
  public struct Properties: OptionSet { public let rawValue: Int; public init(rawValue: Int) { self.rawValue = rawValue }
    public static let force = Properties(rawValue: 1) }
  public var estimatedPropertiesExpectingUpdates: Properties = []
  public static func == (a: UITouch, b: UITouch) -> Bool { a === b }; public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) } }
public class UIEvent { public func coalescedTouches(for touch: UITouch) -> [UITouch]? { nil } }
open class UIResponder {
  open func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
  open func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
  open func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
  open func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {} }
open class UIView: UIResponder {
  public init(frame: CGRect) {}; public convenience override init() { self.init(frame: CGRect.zero) }
  public required init?(coder: NSCoder) {}
  open var backgroundColor: UIColor?; public var frame: CGRect = .zero; public var bounds: CGRect = .zero
  public var isMultipleTouchEnabled = false; public var contentScaleFactor: CGFloat = 2; public var alpha: CGFloat = 1
  public var isHidden = false; public var clipsToBounds = false; public var tag = 0; public var layer = CALayer()
  public var translatesAutoresizingMaskIntoConstraints = true; public var autoresizingMask: UIViewAutoresizing = []
  public var superview: UIView?; public var window: UIWindow?
  public func addSubview(_ v: UIView) {}; public func removeFromSuperview() {}; public var isUserInteractionEnabled = true
  public func addGestureRecognizer(_ g: UIGestureRecognizer) {}; open func layoutSubviews() {}
  public var topAnchor = NSLayoutYAxisAnchor(); public var bottomAnchor = NSLayoutYAxisAnchor(); public var centerYAnchor = NSLayoutYAxisAnchor()
  public var leadingAnchor = NSLayoutXAxisAnchor(); public var trailingAnchor = NSLayoutXAxisAnchor(); public var centerXAnchor = NSLayoutXAxisAnchor()
  public var widthAnchor = NSLayoutDimension(); public var heightAnchor = NSLayoutDimension()
  public var safeAreaLayoutGuide = UILayoutGuide()
  public struct LayoutRegion { public enum AdaptivityAxis { case horizontal, vertical }
    public static func safeArea(cornerAdaptation: AdaptivityAxis? = nil) -> LayoutRegion { LayoutRegion() } }
  public func layoutGuide(for region: LayoutRegion) -> UILayoutGuide { safeAreaLayoutGuide } }
public struct UIControlEvent: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }
  public static let valueChanged = UIControlEvent(rawValue: 4096); public static let touchUpInside = UIControlEvent(rawValue: 64) }
open class UIControl: UIView { public typealias Event = UIControlEvent; public var isEnabled = true
  public func addTarget(_ target: Any?, action: Selector, for e: UIControl.Event) {} }
public class UISegmentedControl: UIControl { public init(items: [Any]?) { super.init(frame: .zero) }; public required init?(coder: NSCoder) { super.init(coder: coder) }; public var selectedSegmentIndex = 0
  public static let noSegment = -1; public func setEnabled(_ e: Bool, forSegmentAt i: Int) {} }
public class UISlider: UIControl { public var value: Float = 0; public var minimumValue: Float = 0; public var maximumValue: Float = 1 }
public class UIColorWell: UIControl { public var supportsAlpha = true; public var title: String?; public var selectedColor: UIColor? }
public class UIFont { public static func monospacedDigitSystemFont(ofSize s: CGFloat, weight: UIFontWeight) -> UIFont { UIFont() } }
public struct UIFontWeight { public static let regular = UIFontWeight() }
public class UILabel: UIView { public var text: String?; public var font: UIFont?; public var textColor: UIColor?; public var numberOfLines = 1 }
public enum UIButtonType: Int { case custom, system }
public class UIImage { public init?(systemName: String) {}
  public enum SymbolScale: Int { case small, medium, large }
  public class SymbolConfiguration { public init(scale: SymbolScale) {} } }
public struct NSDirectionalRectEdge: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }
  public static let leading = NSDirectionalRectEdge(rawValue: 2); public static let trailing = NSDirectionalRectEdge(rawValue: 8) }
public class UIButton: UIControl {
  public var menu: UIMenu?; public var showsMenuAsPrimaryAction = false; public var configuration: Configuration?
  public struct Configuration { public var title: String?; public var image: UIImage?; public var preferredSymbolConfigurationForImage: UIImage.SymbolConfiguration?
    public var imagePlacement: NSDirectionalRectEdge = .leading; public var imagePadding: CGFloat = 0
    public static func gray() -> Configuration { Configuration() }; public static func filled() -> Configuration { Configuration() } }
  public convenience init(type: UIButtonType) { self.init(frame: .zero) }
  public convenience init(configuration: Configuration) { self.init(frame: .zero) } }
public class UIVisualEffect {}
public enum UIBlurEffectStyle: Int { case systemThinMaterial }
public class UIBlurEffect: UIVisualEffect { public init(style: UIBlurEffectStyle) {} }
public class UIVisualEffectView: UIView { public init(effect: UIVisualEffect?) { super.init(frame: .zero) }; public required init?(coder: NSCoder) { super.init(coder: coder) }; public var contentView = UIView(frame: .zero) }
public enum NSLayoutConstraintAxis: Int { case horizontal, vertical }
public enum UIStackViewAlignment: Int { case fill, center }
public class UIStackView: UIView { public init(arrangedSubviews: [UIView]) { super.init(frame: .zero) }; public required init?(coder: NSCoder) { super.init(coder: coder) }
  public var axis: NSLayoutConstraintAxis = .horizontal; public var spacing: CGFloat = 0; public var alignment: UIStackViewAlignment = .fill
  public func setCustomSpacing(_ s: CGFloat, after v: UIView) {}; public var arrangedSubviews: [UIView] { [] }
  public func addArrangedSubview(_ v: UIView) {}; public func insertArrangedSubview(_ v: UIView, at i: Int) {} }
public struct UIPopoverArrowDirection: OptionSet { public let rawValue: UInt; public init(rawValue: UInt) { self.rawValue = rawValue }; public static let up = UIPopoverArrowDirection(rawValue: 1) }
public class UIPopoverPresentationController { public var sourceView: UIView?; public var sourceRect: CGRect = .zero; public var permittedArrowDirections: UIPopoverArrowDirection = .up }
public enum UIModalPresentationStyle: Int { case automatic, popover }
open class UIViewController: UIResponder { public override init() {}; public init(nibName: String?, bundle: Bundle?) {}; open func viewDidLoad() {}
  public var modalPresentationStyle: UIModalPresentationStyle = .automatic; public var preferredContentSize: CGSize = .zero
  public var presentedViewController: UIViewController? { nil }; public func dismiss(animated: Bool, completion: (() -> Void)? = nil) {}; open func viewDidAppear(_ animated: Bool) {}; public var view: UIView! = UIView(frame: .zero)
  public var popoverPresentationController: UIPopoverPresentationController? { nil }
  open var prefersStatusBarHidden: Bool { false }; open var prefersHomeIndicatorAutoHidden: Bool { false }
  public func present(_ vc: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {} }
public enum UIAlertControllerStyle: Int { case actionSheet, alert }
public enum UIAlertActionStyle: Int { case `default`, cancel, destructive }
public class UIAlertAction { public init(title: String?, style: UIAlertActionStyle, handler: ((UIAlertAction) -> Void)? = nil) {} }
public class UIAlertController: UIViewController { public init(title: String?, message: String?, preferredStyle: UIAlertControllerStyle) { super.init() }
  public func addAction(_ a: UIAlertAction) {}; public var textFields: [UITextField]? { nil }
  public func addTextField(configurationHandler: ((UITextField) -> Void)? = nil) {} }
public enum UIKeyboardType: Int { case `default`, numberPad }
public class UITextField: UIControl { public var text: String?; public var placeholder: String?; public var keyboardType: UIKeyboardType = .default }
public class UIMenuElement { public enum State: Int { case off, on, mixed } }
public class UIMenu: UIMenuElement { public init(title: String = "", children: [UIMenuElement] = []) {} }
public class UIAction: UIMenuElement { public init(title: String = "", state: UIMenuElement.State = .off, handler: @escaping (UIAction) -> Void) {} }
public enum UIGestureRecognizerState: Int { case possible, began, changed, ended, cancelled, failed }
open class UIGestureRecognizer { public init(target: Any?, action: Selector?) {}; public var allowedTouchTypes: [NSNumber] = []
  public var state: UIGestureRecognizerState = .possible; public func location(in view: UIView?) -> CGPoint { .zero }
  public func require(toFail other: UIGestureRecognizer) {} }
public class UIPinchGestureRecognizer: UIGestureRecognizer { public var scale: CGFloat = 1 }
public class UIPanGestureRecognizer: UIGestureRecognizer { public var minimumNumberOfTouches = 1
  public func translation(in view: UIView?) -> CGPoint { .zero }; public func setTranslation(_ t: CGPoint, in view: UIView?) {} }
public class UITapGestureRecognizer: UIGestureRecognizer { public var numberOfTouchesRequired = 1; public var numberOfTapsRequired = 1 }
public class UIActivity {}
public class UIActivityViewController: UIViewController { public init(activityItems: [Any], applicationActivities: [UIActivity]?) { super.init() } }
public class UISwitch: UIControl { public var isOn = false }
