class JobTable:
    def __init__(self):
        self.jobs: list = []  # [number, pipeline, command]

    def add(self, pipeline, command: str) -> int:
        """One above the newest job's number, so numbers free up as jobs finish."""
        number = self.jobs[-1][0] + 1 if self.jobs else 1
        self.jobs.append([number, pipeline, command])
        return number

    def report(self, out, include_running: bool):
        """Prints finished jobs (and running ones too, for the jobs builtin), then drops the finished."""
        finished = []
        for i, (number, pipeline, command) in enumerate(self.jobs):
            marker = {0: "+", 1: "-"}.get(len(self.jobs) - 1 - i, " ")
            if pipeline.is_finished():
                out.write("[%d]%s  %-24s%s\n" % (number, marker, "Done", command))
                finished.append(pipeline)
            elif include_running:
                out.write("[%d]%s  %-24s%s &\n" % (number, marker, "Running", command))
        for pipeline in finished:
            pipeline.stop_stragglers()
        self.jobs = [job for job in self.jobs if job[1] not in finished]
