namespace StyleBro.Tests;

public class TestSdkTests
{
    // 'dotnet test' sets it; a 'dotnet' started with it can leave a worker node holding its output open (TestSdk).
    [Fact]
    public void TheDotnetsATestStarts_DontPassTheirOutputToWorkerNodes() =>
        Assert.Null(Environment.GetEnvironmentVariable(TestSdk.InheritedOutputVariable));
}
