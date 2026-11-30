package br.furb.voip.ramal.events;

import java.time.OffsetDateTime;
import java.util.List;

import org.springframework.http.HttpStatus;
import org.springframework.jdbc.core.RowMapper;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RestController;

import br.furb.voip.ramal.web.ApiException;

/**
 * Estatísticas por ramal, montadas só a partir dos eventos call.completed (modelo de leitura do Ramal).
 *
 * GET /stats/extensions            todos os ramais com alguma chamada
 * GET /extensions/{number}/stats   um ramal
 * GET /stats/events                últimos messageIds processados (prova da deduplicação)
 */
@RestController
public class ExtensionStatsController {

    public record ExtensionStats(String number, int callsMade, int callsReceived, int answered, int missed,
            int rejected, long talkSeconds, OffsetDateTime lastCallAt) {
    }

    public record ProcessedEvent(String messageId, String callId, OffsetDateTime processedAt) {
    }

    private static final RowMapper<ExtensionStats> STATS = (rs, rowNum) -> new ExtensionStats(
            rs.getString("number"), rs.getInt("calls_made"), rs.getInt("calls_received"), rs.getInt("answered"),
            rs.getInt("missed"), rs.getInt("rejected"), rs.getLong("talk_seconds"),
            rs.getObject("last_call_at", OffsetDateTime.class));

    private static final String COLUMNS =
            "number, calls_made, calls_received, answered, missed, rejected, talk_seconds, last_call_at";

    private final JdbcClient jdbc;

    public ExtensionStatsController(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    @GetMapping("/stats/extensions")
    public List<ExtensionStats> all() {
        return jdbc.sql("SELECT " + COLUMNS + " FROM extension_stats ORDER BY number").query(STATS).list();
    }

    @GetMapping("/extensions/{number}/stats")
    public ExtensionStats one(@PathVariable String number) {
        return jdbc.sql("SELECT " + COLUMNS + " FROM extension_stats WHERE number = :number")
                .param("number", number)
                .query(STATS)
                .optional()
                .orElseThrow(() -> new ApiException(HttpStatus.NOT_FOUND, "stats_not_found",
                        "Nenhuma chamada encerrada do ramal " + number + " ainda."));
    }

    @GetMapping("/stats/events")
    public List<ProcessedEvent> events() {
        return jdbc.sql("SELECT message_id, call_id, processed_at FROM processed_events ORDER BY processed_at DESC LIMIT 100")
                .query((rs, rowNum) -> new ProcessedEvent(rs.getString("message_id"), rs.getString("call_id"),
                        rs.getObject("processed_at", OffsetDateTime.class)))
                .list();
    }
}
