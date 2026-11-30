using Central.Api.Workers;
using Xunit;

namespace Central.Tests;

/// <summary>Quantas réplicas do Ramal para a demanda de chamadas.</summary>
public class RamalScalerTests
{
    [Theory]
    [InlineData(0, 1)]   // ninguém falando: fica o mínimo (o Ramal precisa estar no ar para autorizar)
    [InlineData(1, 1)]   // duas pessoas conversando: uma réplica
    [InlineData(2, 2)]   // outra conversa: sobe mais uma
    [InlineData(3, 3)]
    [InlineData(40, 3)]  // nunca passa do máximo
    public void One_replica_per_call_between_min_and_max(int activeCalls, int expected) =>
        Assert.Equal(expected, RamalScaler.Desired(activeCalls, perTask: 1, min: 1, max: 3));

    [Fact]
    public void Several_calls_per_replica_round_up()
    {
        Assert.Equal(1, RamalScaler.Desired(5, perTask: 5, min: 1, max: 4));
        Assert.Equal(2, RamalScaler.Desired(6, perTask: 5, min: 1, max: 4));
    }
}
