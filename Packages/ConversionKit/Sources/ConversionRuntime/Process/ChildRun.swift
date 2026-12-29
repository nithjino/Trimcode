/// Runs one helper process for its owner. `nil` means the owner canceled: before launch, or the
/// result must not be used. Owners such as a conversion attempt register, journal, and cancel
/// each child through their own `ChildRun`; everyone else uses `ProcessRunner.childRun`.
public typealias ChildRun = @Sendable (ProcessRequest) async -> Result<ProcessResult, ProcessLaunchError>?

extension ProcessRunner {
    /// Runs the child on this runner; cancelling the calling task stops it.
    public var childRun: ChildRun {
        { [self] request in
            do {
                let result = try await run(request)
                return result.stopReason == .canceled ? nil : .success(result)
            } catch let error as ProcessLaunchError {
                return .failure(error)
            } catch {
                return nil // Canceled before launch.
            }
        }
    }
}
