import UIKit
public protocol View {}
public protocol Scene {}
public protocol App { associatedtype Body: Scene; var body: Body { get }; init() }
extension App { public static func main() {} }
public struct WindowGroup<Content: View>: Scene { public init(@ViewBuilder content: () -> Content) {} }
@resultBuilder public struct ViewBuilder { public static func buildBlock<C: View>(_ c: C) -> C { c } }
public struct ModifiedView: View {}
public enum Visibility { case automatic, visible, hidden }
extension View {
  public func ignoresSafeArea() -> ModifiedView { ModifiedView() }
  public func statusBarHidden(_ hidden: Bool = true) -> ModifiedView { ModifiedView() }
  public func persistentSystemOverlays(_ v: Visibility) -> ModifiedView { ModifiedView() } }
public struct UIViewControllerRepresentableContext<R> {}
public protocol UIViewControllerRepresentable: View { associatedtype UIViewControllerType: UIViewController
  typealias Context = UIViewControllerRepresentableContext<Self>
  func makeUIViewController(context: Context) -> UIViewControllerType
  func updateUIViewController(_ uiViewController: UIViewControllerType, context: Context) }
