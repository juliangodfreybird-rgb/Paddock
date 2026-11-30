public enum Paddock {
    public static func makeService() -> any PaddockService {
        DefaultPaddockService()
    }
}
