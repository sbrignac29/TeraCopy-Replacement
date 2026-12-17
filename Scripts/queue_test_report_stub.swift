// The queue test compiles QueueViewModel without the report code (JobReport.swift needs the
// Visual Ingest sources), so the end-of-job report write is a no-op here.
extension TransferJob {
    func writeReport(automatic: Bool) async {}
}
