package br.furb.voip.ramal.extension;

import java.sql.Types;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Optional;

import org.springframework.jdbc.core.RowMapper;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class ExtensionRepository {

    private static final String SELECT = """
            SELECT e.number, e.owner, e.department, e.status, e.max_concurrent_calls, e.updated_at,
                   (SELECT count(*) FROM call_sessions s
                     WHERE s.status = 'open' AND (s.caller = e.number OR s.callee = e.number)) AS open_sessions
              FROM extensions e
            """;

    private static final RowMapper<Extension> MAPPER = (rs, rowNum) -> new Extension(
            rs.getString("number"),
            rs.getString("owner"),
            rs.getString("department"),
            rs.getString("status"),
            rs.getInt("max_concurrent_calls"),
            rs.getInt("open_sessions"),
            rs.getObject("updated_at", OffsetDateTime.class));

    private final JdbcClient jdbc;

    public ExtensionRepository(JdbcClient jdbc) {
        this.jdbc = jdbc;
    }

    public List<Extension> findAll() {
        return jdbc.sql(SELECT + " ORDER BY e.number").query(MAPPER).list();
    }

    public Optional<Extension> find(String number) {
        return jdbc.sql(SELECT + " WHERE e.number = :number")
                .param("number", number)
                .query(MAPPER)
                .optional();
    }

    /**
     * Cria ou altera um ramal. Parâmetro null = mantém o valor atual (ou o padrão, se o ramal é novo:
     * owner "Ramal N", status active, limite 1).
     */
    public void upsert(String number, String owner, String department, String status, Integer maxConcurrentCalls) {
        jdbc.sql("""
                INSERT INTO extensions (number, owner, department, status, max_concurrent_calls)
                VALUES (:number, COALESCE(:owner, 'Ramal ' || :number), :department,
                        COALESCE(:status, 'active'), COALESCE(:max, 1))
                ON CONFLICT (number) DO UPDATE
                   SET owner = COALESCE(:owner, extensions.owner),
                       department = COALESCE(:department, extensions.department),
                       status = COALESCE(:status, extensions.status),
                       max_concurrent_calls = COALESCE(:max, extensions.max_concurrent_calls),
                       updated_at = now()
                """)
                .param("number", number)
                .param("owner", owner, Types.VARCHAR)
                .param("department", department, Types.VARCHAR)
                .param("status", status, Types.VARCHAR)
                .param("max", maxConcurrentCalls, Types.INTEGER)
                .update();
    }
}
